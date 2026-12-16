#!/bin/sh
# glinet-vlan-qos.sh - Per-VLAN/SSID bandwidth priority for GL.iNet routers
# WAN-rooted HTB + optional bridge shaping + SQM mode
# GPLv3 - see LICENSE

# No pipefail: the pipelines here feed from `ip` into `needle-in-haystack` tools,
# and a short reader closing the pipe would turn a successful query into a fatal
# SIGPIPE. `set -u` catches the unset-variable class of bug that actually bites.
set -eu

VERSION="1.2.0"

MAIN_SCRIPT="/usr/local/sbin/glinet-vlan-qos.sh"
CONF_FILE="/etc/gl-qos-vlan.conf"
# Where interfaces come from. Overridable so the tests can present a fake set of
# bridges without a router.
NET_DIR="${NET_DIR:-/sys/class/net}"
LOG_TAG="gl-qos"
MODEL=""
WAN_IF="eth0"
WAN_BW_UP=0
QOS_MODE="qos"
PERSISTENT=0
CAKE_ENABLE=1

usage() {
  cat <<EOF
glinet-vlan-qos $VERSION - per-VLAN QoS for GL.iNet routers

Usage: $0 <command>

Commands:
  start       apply QoS/SQM using /etc/gl-qos-vlan.conf
  stop        remove qdiscs, filters and nft table
  restart     stop then apply
  status      show model, WAN, qdiscs, classes and nft rules
  detect      detect the model and list the bridges that would be shaped
  detect-vlans  list bridges/interfaces without touching traffic
  uninstall   stop shaping and remove persistence hooks and scripts
  version     print the version

Config: $CONF_FILE
EOF
}

log_info() { logger -t "$LOG_TAG" -p info "INFO: $*"; }
log_err() { logger -t "$LOG_TAG" -p err "ERR: $*"; echo "ERR: $*" >&2; }

has_tc() { command -v tc >/dev/null 2>&1; }
has_nft() { command -v nft >/dev/null 2>&1; }

require_tc() {
  has_tc && return 0
  log_err "tc is not installed; install it first: opkg update && opkg install tc-full kmod-sched-cake"
  return 1
}

# ---------- Model detection ----------
detect_model() {
  local board
  if [ -n "${QOS_MODEL:-}" ] && [ "${QOS_MODEL}" != "unknown" ]; then
    MODEL="$QOS_MODEL"
    echo "Configured model: $MODEL"
    return 0
  fi
  # BOARD_FILE is overridable for the tests; the mappings follow the table in
  # wiki/Supported-Models.md. The previous table mixed BE3600 (Slate 7) up with
  # Flint 3 (BE9300), so two models were reported under the wrong name.
  board=$(cat "${BOARD_FILE:-/etc/board.json}" 2>/dev/null || echo '{}')
  case "$board" in
    *'"glinet,gl-be9300"'*) MODEL="flint3" ;;
    *'"glinet,gl-mt6000"'*) MODEL="flint2" ;;
    *'"glinet,gl-be14000"'*) MODEL="flint4" ;;
    *'"glinet,gl-be3600"'*) MODEL="slate7" ;;
    *'"glinet,gl-be10000"'*) MODEL="slate7pro" ;;
    *'"glinet,gl-mt3600be"'*) MODEL="beryl7" ;;
    *'"glinet,gl-be6500"'*) MODEL="flint3e" ;;
    *'"glinet,gl-vb7200be"'*) MODEL="velica7" ;;
    *'"glinet,gl-vb3600be"'*) MODEL="velica7node" ;;
    *'"qcom,sdxpinn-idp"'*) MODEL="e5800" ;;
    # Boards that only carry the SoC string are Flint 3 hardware.
    *'"qcom,ipq5332-ap-mi01.6"'*|*'"qcom,ipq5332-ap-mi04.1-v1"'*) MODEL="flint3" ;;
    *) MODEL="unknown" ;;
  esac
  echo "Detected model: $MODEL"
}

# ---------- Config loading ----------
load_config() {
  # shellcheck disable=SC1090  # path is fixed above; shellcheck cannot follow a source
  if [ -f "$CONF_FILE" ]; then . "$CONF_FILE"; fi
  : "${WAN_BW_UP:=0}"
  : "${QOS_LAN_BW_UP:=200000}"
  : "${QOS_IOT_BW_UP:=100000}"
  : "${QOS_GUEST_BW_UP:=100000}"
  : "${QOS_TAILSCALE_BW_UP:=200000}"
  : "${QOS_MODE:=qos}"
  : "${CAKE_ENABLE:=1}"
  : "${PERSISTENT:=0}"
  # A hand-edited config with a typo used to reach `[ -gt ]` and abort the run
  # with "bad number"; fall back to zero and say so instead.
  # Only the upload ceiling is enforced: shaping happens on egress (WAN and the
  # bridge towards clients). There is no ingress/IFB path, so the *_BW_DOWN keys
  # in older configs are read and ignored, not silently honoured.
  val=""
  for v in WAN_BW_UP QOS_LAN_BW_UP QOS_IOT_BW_UP QOS_GUEST_BW_UP QOS_TAILSCALE_BW_UP; do
    eval "val=\${$v}"
    case "$val" in
      ''|*[!0-9]*) log_err "$v is not a whole number (\"$val\"); using 0"; eval "$v=0" ;;
    esac
  done
}

# ---------- WAN detection ----------
detect_wan() {
  local def
  # One reader, no `head`: a short reader closes the pipe and `ip` dies of SIGPIPE.
  def=$(ip -4 route show default 2>/dev/null | awk 'NR==1 {print $5}')
  [ -n "$def" ] && WAN_IF="$def"
  [ -d "$NET_DIR/$WAN_IF" ] || WAN_IF="eth0"
  echo "WAN interface: $WAN_IF"
}

# ---------- HTB helpers ----------
add_qdisc_htb() {
  local dev="$1" handle="$2" default="$3"
  tc qdisc add dev "$dev" handle "$handle:" root htb default "$default" 2>/dev/null || \
    tc qdisc change dev "$dev" handle "$handle:" root htb default "$default" 2>/dev/null || \
    log_err "Failed to set HTB qdisc on $dev"
}

add_htb_class() {
  local dev="$1" parent="$2" classid="$3" rate="$4" ceil="$5" burst="$6" prio="$7"
  tc class add dev "$dev" parent "$parent" classid "$classid" htb rate "${rate}kbit" ceil "${ceil}kbit" burst "${burst}" prio "$prio" 2>/dev/null || \
    tc class change dev "$dev" parent "$parent" classid "$classid" htb rate "${rate}kbit" ceil "${ceil}kbit" burst "${burst}" prio "$prio" 2>/dev/null || \
    log_err "Failed to add/change class $classid on $dev"
}

add_cake_leaf() {
  [ "${CAKE_ENABLE}" != "1" ] && return 0
  local dev="$1" parent="$2" handle="$3" args="$4"
  tc qdisc add dev "$dev" parent "$parent" handle "$handle:" cake ethernet $args 2>/dev/null || \
    log_err "Failed to attach CAKE to $dev parent $parent handle $handle"
}

add_fw_filter() {
  local dev="$1" parent="$2" pref="$3" mark="$4" flowid="$5"
  # tc fw filter works on both tc-tiny and tc-full (kernel-level)
  tc filter add dev "$dev" parent "$parent" protocol ip pref "$pref" handle "$mark" fw flowid "$flowid" 2>/dev/null || \
    log_err "Failed to add fw filter mark $mark on $dev"
}

# ---------- nft classification ----------
setup_nft() {
  has_nft || return 0
  nft delete table inet gl-qos 2>/dev/null || true
  nft 'add table inet gl-qos' 2>/dev/null || true

  # prerouting: classify by ingress bridge interface
  nft 'add chain inet gl-qos mangle_prerouting { type filter hook prerouting priority mangle; policy accept; }' 2>/dev/null || true
  nft 'add chain inet gl-qos mangle_forward { type filter hook forward priority mangle; policy accept; }' 2>/dev/null || true

  # Dynamically add rules for all discovered bridges
  local idx=0
  for br in "$NET_DIR"/br-*; do
    [ -d "$br" ] || continue
    br=$(basename "$br")
    idx=$((idx + 1))
    local mark=$((16 + (idx - 1) * 16))
    nft "add rule inet gl-qos mangle_prerouting iifname \"$br\" meta mark set $mark" 2>/dev/null || true
    nft "add rule inet gl-qos mangle_forward iifname \"$br\" meta mark set $mark" 2>/dev/null || true
  done

  # Add tailscale0 if present
  if [ -d "$NET_DIR/tailscale0" ]; then
    idx=$((idx + 1))
    local mark=$((16 + (idx - 1) * 16))
    nft "add rule inet gl-qos mangle_prerouting iifname \"tailscale0\" meta mark set $mark" 2>/dev/null || true
    nft "add rule inet gl-qos mangle_forward iifname \"tailscale0\" meta mark set $mark" 2>/dev/null || true
  fi

  # output: classify locally generated traffic to WAN
  nft 'add chain inet gl-qos mangle_output { type filter hook output priority mangle; policy accept; }' 2>/dev/null || true
  nft "add rule inet gl-qos mangle_output oifname \"$WAN_IF\" meta mark set 0x10" 2>/dev/null || true
}

# ---------- Stop / cleanup ----------
stop_qos() {
  detect_wan
  tc qdisc del dev "$WAN_IF" root 2>/dev/null || true
  # Dynamically clean up all discovered bridges
  for br in $(list_bridges); do
    tc qdisc del dev "$br" root 2>/dev/null || true
  done
  has_nft && nft delete table inet gl-qos 2>/dev/null || true
  log_info "Stopped QoS on $WAN_IF"
}

# ---------- Bridge list ----------
# Canonical order, so fwmarks and class ids are stable across boots and match the
# documentation: br-lan, br-iot, br-guest, tailscale0, then any other bridge
# alphabetically. IFB devices are egress shapers, not client networks, so they are
# skipped - the old loops counted them and shifted every mark.
list_bridges() {
  for name in br-lan br-iot br-guest tailscale0; do
    [ -d "$NET_DIR/$name" ] || continue
    echo "$name"
  done
  for dir in "$NET_DIR"/br-*; do
    [ -d "$dir" ] || continue
    name=$(basename "$dir")
    case "$name" in
      *-ifb|br-lan|br-iot|br-guest) continue ;;
    esac
    echo "$name"
  done
}

# ---------- Get bandwidth config for a bridge ----------
# Maps bridge names to config variables, with sensible defaults.
# Custom bridges default to lan-like bandwidth.
# Returns: "up_bw priority"
get_bw_config() {
  local br="$1" config_name up_bw prio
  case "$br" in
    br-lan|lan) config_name="LAN" ;;
    br-iot|iot) config_name="IOT" ;;
    br-guest|guest) config_name="GUEST" ;;
    tailscale0|tailscale) config_name="TAILSCALE" ;;
    br-*) config_name=$(echo "$br" | sed 's/br-//' | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
    *) config_name=$(echo "$br" | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
  esac

  # Interface names come from the kernel, which allows characters that would be
  # syntax once the name is interpolated into eval. Keep [A-Z0-9_] only.
  case "$config_name" in
    ''|*[!A-Z0-9_]*) config_name="CUSTOM" ;;
  esac

  eval "up_bw=\${QOS_${config_name}_BW_UP:-}"
  eval "prio=\${QOS_PRIO_${config_name}:-}"

  # Defaults if not set
  [ -z "$up_bw" ] && up_bw=200000
  [ -z "$prio" ] && {
    case "$config_name" in
      LAN|TAILSCALE) prio=1 ;;
      IOT) prio=2 ;;
      *) prio=3 ;;
    esac
  }

  echo "$up_bw $prio"
}

# ---------- WAN-rooted QoS ----------
apply_wan_rooted_qos() {
  local action="$1"
  require_tc || return 1
  [ "$WAN_BW_UP" -gt 0 ] || { log_err "WAN_BW_UP not set; cannot apply WAN-rooted QoS"; return 1; }

  case "$action" in
    start|restart)
      stop_qos || true
      log_info "Applying WAN-rooted QoS on $WAN_IF upload=${WAN_BW_UP}kbit mode=$QOS_MODE model=$MODEL"
      detect_wan
      setup_nft

      # Root on WAN egress. The default points at the root class (1:1), which
      # exists; pointing it at an undeclared class silently loses unmarked traffic.
      add_qdisc_htb "$WAN_IF" 1 1
      add_htb_class "$WAN_IF" 1: 1:1 "$WAN_BW_UP" "$WAN_BW_UP" 1500 1

      # One ordered pass: fwmark and class id both derive from the position, so
      # br-lan is 0x10 / 1:10, br-iot 0x20 / 1:20, and so on.
      local idx=0
      local br mark bw_data up_bw prio classid bridge_handle
      for br in $(list_bridges); do
        idx=$((idx + 1))
        mark=$((idx * 16))
        bw_data=$(get_bw_config "$br")
        up_bw=$(echo "$bw_data" | awk '{print $1}')
        prio=$(echo "$bw_data" | awk '{print $2}')
        classid=$(printf '1:%x' "$mark")

        add_htb_class "$WAN_IF" 1:1 "$classid" "$up_bw" "$WAN_BW_UP" 1500 "$prio"
        add_fw_filter "$WAN_IF" 1: "$mark" "$mark" "$classid"
        add_cake_leaf "$WAN_IF" "$classid" "$mark" "besteffort triple-isolate"
      done

      # Bridge-level shaping, bridges only (tailscale0 is not a bridge and its
      # egress is already shaped by the WAN class above).
      idx=0
      for br in $(list_bridges); do
        case "$br" in br-*) ;; *) continue ;; esac
        idx=$((idx + 1))
        bw_data=$(get_bw_config "$br")
        up_bw=$(echo "$bw_data" | awk '{print $1}')
        bridge_handle=$((2 + idx))
        add_qdisc_htb "$br" "${bridge_handle}:" 1
        add_htb_class "$br" "${bridge_handle}:1" "${bridge_handle}:10" "$up_bw" "$WAN_BW_UP" 1500 1
        add_cake_leaf "$br" "${bridge_handle}:10" 10 "besteffort"
      done
      ;;
    stop)
      stop_qos
      ;;
  esac
}

# ---------- SQM mode ----------
apply_sqm() {
  local action="$1"
  case "$action" in
    start|restart)
      require_tc || return 1
      stop_qos || true
      [ "$WAN_BW_UP" -gt 0 ] || { log_err "WAN_BW_UP not set for SQM"; return 1; }
      log_info "Applying SQM CAKE diffserv on $WAN_IF at $WAN_BW_UP kbit"
      detect_wan
      local bw="${WAN_BW_UP}kbit"
      tc qdisc add dev "$WAN_IF" root cake bandwidth "$bw" ethernet diffserv3 2>/dev/null || \
        tc qdisc change dev "$WAN_IF" root cake bandwidth "$bw" ethernet diffserv3 2>/dev/null || \
        log_err "Failed to apply SQM CAKE on $WAN_IF"
      ;;
    stop)
      detect_wan
      tc qdisc del dev "$WAN_IF" root 2>/dev/null || true
      log_info "Stopped SQM on $WAN_IF"
      ;;
  esac
}

apply_qos() {
  local action="$1"
  case "$QOS_MODE" in
    sqm) apply_sqm "$action" ;;
    qos|*) apply_wan_rooted_qos "$action" ;;
  esac
}

# ---------- Status ----------
status() {
  echo "=== QoS Status ==="
  echo "Mode: $QOS_MODE"
  echo "Model: $MODEL"
  echo "WAN: $WAN_IF"
  echo "WAN_BW_UP: $WAN_BW_UP kbit"
  echo "Ingress: not shaped (egress only)"
  echo "--- tc qdisc ---"
  tc qdisc show dev "$WAN_IF" 2>/dev/null || true
  echo "--- Discovered bridges ---"
  local idx=0 mark
  for br in $(list_bridges); do
    idx=$((idx + 1))
    mark=$((idx * 16))
    bw_data=$(get_bw_config "$br")
    echo "  $br (fwmark: 0x$(printf '%x' "$mark"), class 1:$(printf '%x' "$mark"), $bw_data kbit/prio)"
    tc qdisc show dev "$br" 2>/dev/null || true
  done
  echo "--- nft ---"
  if has_nft; then
    nft list table inet gl-qos 2>/dev/null || echo "nft present, no gl-qos table (QoS not applied)"
  else
    echo "nft not present"
  fi
}

# ---------- Detect VLANs / bridges ----------
detect_vlans() {
  echo "=== Detected Bridges / VLANs ==="
  echo "Discovered via $NET_DIR:"
  local idx=0 found=0 mark
  for br in $(list_bridges); do
    idx=$((idx + 1))
    mark=$((idx * 16))
    echo "  $br (fwmark: 0x$(printf '%x' "$mark"))"
    found=1
  done
  [ "$found" -eq 0 ] && echo "  (no bridges found)"
  echo ""

  echo "=== All network interfaces ==="
  for iface in "$NET_DIR"/*; do
    iface=$(basename "$iface")
    if [ -d "$NET_DIR/$iface/bridge" ] 2>/dev/null; then
      echo "  $iface (bridge)"
    fi
  done | sort -u
}
install() {
  local src
  src="$(dirname "$0")/glinet-vlan-qos.sh"
  if [ "$(readlink -f "$src" 2>/dev/null || echo "$src")" = "$MAIN_SCRIPT" ]; then
    log_info "$MAIN_SCRIPT is already installed; use install.sh from a checkout to update it"
    return 0
  fi
  [ -f "$src" ] || { log_err "no glinet-vlan-qos.sh beside this script; run install.sh instead"; return 1; }
  command install -m 0755 "$src" "$MAIN_SCRIPT"
  log_info "Installed $MAIN_SCRIPT from $src"
}

uninstall() {
  stop_qos || true
  rm -f /usr/local/sbin/glinet-vlan-qos.sh /usr/local/sbin/glinet-vlan-qos-setup.sh
  if [ -f /etc/rc.local ]; then
    # Remove the stanza the wizard wrote: from its marker to the closing `fi`.
    awk '/^# VLAN QoS persistence$/ {skip=1; next} skip && /^fi$/ {skip=0; next} !skip' \
      /etc/rc.local > /etc/rc.local.qos-tmp && mv /etc/rc.local.qos-tmp /etc/rc.local
    chmod 755 /etc/rc.local
  fi
  rm -f /etc/sysupgrade.conf.d/glinet-qos.conf /etc/gl-switch.d/vlan-qos.sh
  log_info "Uninstalled glinet-vlan-qos scripts"
}

# ---------- Main ----------
case "${1:-}" in
  start|restart)
    load_config
    detect_model
    [ "$MODEL" = "unknown" ] && log_err "Unknown model; run setup wizard or set QOS_MODEL"
    apply_qos start
    ;;
  stop)
    load_config
    detect_wan
    stop_qos
    ;;
  status)
    load_config
    detect_model
    status
    ;;
  detect)
    detect_model
    detect_vlans
    ;;
  detect-vlans)
    detect_vlans
    ;;
  install)
    install
    ;;
  uninstall)
    uninstall
    ;;
  version|--version|-v)
    echo "glinet-vlan-qos $VERSION"
    ;;
  help|--help|-h)
    usage
    ;;
  *)
    usage
    exit 1
    ;;
esac
