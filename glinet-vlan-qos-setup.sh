#!/bin/sh
# glinet-vlan-qos-setup.sh - Interactive setup wizard for GL.iNet bandwidth QoS
# GPLv3 - see LICENSE

set -eu

VERSION="1.2.0"

MAIN_SCRIPT="/usr/local/sbin/glinet-vlan-qos.sh"
CONF_FILE="/etc/gl-qos-vlan.conf"
# See the note in glinet-vlan-qos.sh: tests present a fake interface set here.
NET_DIR="${NET_DIR:-/sys/class/net}"

# busybox `read -p` accepts the flag and prints nothing, so every prompt in this
# wizard was invisible on the router. Ask prints, then reads.
ask() {
  # ask <variable> <prompt> [default]
  _ask_prompt="$2"
  _ask_default="${3:-}"
  printf '%s' "$_ask_prompt"
  IFS= read -r _ask_value || _ask_value=""
  [ -z "$_ask_value" ] && _ask_value="$_ask_default"
  eval "$1=\$_ask_value"
}

ask_number() {
  # ask_number <variable> <prompt> <default>
  _num=""
  while :; do
    ask "$1" "$2" "$3"
    eval "_num=\$$1"
    case "$_num" in
      ''|*[!0-9]*) log_warn "'$_num' is not a whole number of kbps; try again" ;;
      *) return 0 ;;
    esac
  done
}

log_info() { echo "INFO: $*"; }
log_warn() { echo "WARN: $*"; }
log_err() { echo "ERR: $*" >&2; }

# ---------- Model detection ----------
detect_model() {
  local board
  board=$(cat /etc/board.json 2>/dev/null || echo '{}')
  case "$board" in
    *'"glinet,gl-be14000"'*|*'"glinet,gl-mt6000"'*|*'"glinet,gl-be10000"'*|*'"glinet,gl-mt3600be"'*) echo "flint2" ;;
    *'"qcom,ipq5332-ap-mi01.6"'*|*'"glinet,gl-be3600"'*|*'"qcom,ipq5332-ap-mi04.1-v1"'*) echo "flint3" ;;
    *'"glinet,gl-vb7200be"'*) echo "velica7" ;;
    *'"glinet,gl-vb3600be"'*) echo "velica7node" ;;
    *'"qcom,sdxpinn-idp"'*) echo "e5800" ;;
    *) echo "unknown" ;;
  esac
}

# ---------- Step 0: Mode selection ----------
select_mode() {
  echo ""
  echo "=== Step 0: Traffic Shaping Mode ==="
  echo "1) QoS (HTB + CAKE) - WAN-rooted per-VLAN priority"
  echo "2) SQM (CAKE diffserv) - Smart Queue Management on WAN only"
  ask mode "Select mode [1-2]: "
  case "$mode" in
    2) QOS_MODE="sqm" ;;
    1|*) QOS_MODE="qos" ;;
  esac
  echo "QOS_MODE=$QOS_MODE"
}

# ---------- Step 1: Model selection ----------
select_model() {
  echo ""
  echo "=== Step 1: Router Model ==="
  echo "1) GL.iNet Flint 2 (GL-MT6000)"
  echo "2) GL.iNet Flint 3 (GL-BE9300)"
  echo "3) GL.iNet Flint 4 (GL-BE14000)"
  echo "4) GL.iNet Slate 7 (GL-BE3600)"
  echo "5) GL.iNet Slate 7 Pro (GL-BE10000)"
  echo "6) GL.iNet Beryl 7 (GL-MT3600BE)"
  echo "7) GL.iNet Flint 3e (GL-BE6500)"
  echo "8) Auto-detect"
  ask m "Select model [1-8]: "
  case "$m" in
    1) QOS_MODEL="flint2" ;;
    2) QOS_MODEL="flint3" ;;
    3) QOS_MODEL="flint4" ;;
    4) QOS_MODEL="slate7" ;;
    5) QOS_MODEL="slate7pro" ;;
    6) QOS_MODEL="beryl7" ;;
    7) QOS_MODEL="flint3e" ;;
    8|*)
      detected=$(detect_model)
      if [ "$detected" = "unknown" ]; then
        echo "WARN: Could not auto-detect model. Continuing with Flint 2 defaults."
        echo "This is not recommended. If issues occur, please select your model manually."
        ask confirm "Continue anyway? [y/N]: "
        case "$confirm" in
          y|Y|yes) : ;;
          *) log_err "Aborted"; exit 1 ;;
        esac
        detected="flint2"
      fi
      QOS_MODEL="$detected"
      ;;
  esac
  echo "QOS_MODEL=$QOS_MODEL"
}

# ---------- Step 2: Persistence ----------
select_persistence() {
  echo ""
  echo "=== Step 2: Persistence ==="
  echo "1) Enable (survives reboot and firmware upgrade)"
  echo "2) Disable (manual only)"
  ask p "Select [1-2]: "
  case "$p" in
    1) PERSISTENT=1 ;;
    2|*) PERSISTENT=0 ;;
  esac
  echo "PERSISTENT=$PERSISTENT"
}

# ---------- Dynamic bridge discovery ----------
# Discover all bridge interfaces and map them to VLAN classes.
discover_bridges() {
  local idx=0
  local br
  for br in "$NET_DIR"/br-*; do
    [ -d "$br" ] || continue
    br=$(basename "$br")
    idx=$((idx + 1))
    local mark=$((16 + (idx - 1) * 16))  # 0x10, 0x20, 0x30, ...
    echo "${br} ${mark}"
  done
  # Add tailscale0 if present
  if [ -d "$NET_DIR/tailscale0" ]; then
    idx=$((idx + 1))
    local mark=$((16 + (idx - 1) * 16))
    echo "tailscale0 ${mark}"
  fi
}

# ---------- Step 3: Bridge Priority ----------
select_priority() {
  echo ""
  echo "=== Step 3: Bridge Priority ==="
  echo "Assign priority 1 (highest) to 3 (lowest) for traffic on each bridge:"

  # Dynamically discover all bridges + tailscale0
  local discovered=""
  for br in "$NET_DIR"/br-*; do
    [ -d "$br" ] || continue
    br=$(basename "$br")
    # Skip IFB devices (e.g., br-lan-ifb) — they're for traffic mirroring, not QoS
    case "$br" in
      *-ifb) continue ;;
    esac
    discovered="$discovered $br"
  done
  # Add tailscale0 if present
  [ -d "$NET_DIR/tailscale0" ] && discovered="$discovered tailscale0"

  for b in $discovered; do
    ask pri "Priority for $b (1-3, 0 to skip): "
    case "$b" in
      br-lan|lan) config_name="LAN" ;;
      br-iot|iot) config_name="IOT" ;;
      br-guest|guest) config_name="GUEST" ;;
      tailscale0|tailscale) config_name="TAILSCALE" ;;
      br-*) config_name=$(echo "$b" | sed 's/br-//' | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
      *) config_name=$(echo "$b" | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
    esac

    case "$pri" in
      1|2|3)
        case "$config_name" in
          LAN) PRIOR_LAN=$pri ;;
          IOT) PRIOR_IOT=$pri ;;
          GUEST) PRIOR_GUEST=$pri ;;
          TAILSCALE) PRIOR_TAILSCALE=$pri ;;
          *) eval "PRIOR_${config_name}=${pri}" ;;
        esac
        # Also set the bandwidth priority variable for this bridge
        eval "QOS_PRIO_${config_name}=\${pri}"
        ;;
      *)
        case "$config_name" in
          LAN) PRIOR_LAN=skip ;;
          IOT) PRIOR_IOT=skip ;;
          GUEST) PRIOR_GUEST=skip ;;
          TAILSCALE) PRIOR_TAILSCALE=skip ;;
          *) eval "PRIOR_${config_name}=skip" ;;
        esac
        ;;
    esac
  done
}

# ---------- Step 4: WAN Bandwidth ----------
select_bandwidth() {
  echo ""
  echo "=== Step 4: WAN Bandwidth ==="
  # Upload only: the engine shapes egress. There is no ingress/IFB path, so
  # asking for a download limit would promise something nothing enforces.
  ask_number WAN_BW_UP "WAN upload limit (kbps, e.g. 100000 for 100Mbps): " 100000
  echo "WAN_BW_UP=$WAN_BW_UP"
}

# ---------- Get config value helper ----------
# In POSIX sh, indirect variable expansion isn't available. Instead we
# check if the variable was set during the interactive wizard run by
# reading it from the environment via a case dispatch.
get_config_value() {
  local varname="$1"
  # Always succeed: an unset value is a normal answer, not an error. Returning
  # the status of `[ -n ]` made `x=$(get_config_value ...)` fatal under set -e.
  case "$varname" in
    QOS_LAN_BW_UP)     [ -n "${QOS_LAN_BW_UP:-}" ] && echo "${QOS_LAN_BW_UP}" ;;
    QOS_IOT_BW_UP)     [ -n "${QOS_IOT_BW_UP:-}" ] && echo "${QOS_IOT_BW_UP}" ;;
    QOS_GUEST_BW_UP)   [ -n "${QOS_GUEST_BW_UP:-}" ] && echo "${QOS_GUEST_BW_UP}" ;;
    QOS_TAILSCALE_BW_UP)     [ -n "${QOS_TAILSCALE_BW_UP:-}" ] && echo "${QOS_TAILSCALE_BW_UP}" ;;
    PRIOR_LAN)     [ -n "${PRIOR_LAN:-}" ] && echo "${PRIOR_LAN}" ;;
    PRIOR_IOT)     [ -n "${PRIOR_IOT:-}" ] && echo "${PRIOR_IOT}" ;;
    PRIOR_GUEST)   [ -n "${PRIOR_GUEST:-}" ] && echo "${PRIOR_GUEST}" ;;
    PRIOR_TAILSCALE) [ -n "${PRIOR_TAILSCALE:-}" ] && echo "${PRIOR_TAILSCALE}" ;;
    *) ;;
  esac
  return 0
}

# ---------- Bridge list ----------
# Same order as the engine, so the config written here describes the classes the
# engine will build: br-lan, br-iot, br-guest, tailscale0, then any other bridge.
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

# ---------- Write config ----------
# emit_config prints the file; write_config decides whether it is printed or saved,
# which is what makes --dry-run possible off-device.
emit_config() {
  {
    echo "# Generated by glinet-vlan-qos-setup.sh"
    echo "QOS_MODE=$QOS_MODE"
    echo "QOS_MODEL=$QOS_MODEL"
    echo "PERSISTENT=$PERSISTENT"
    echo "WAN_BW_UP=$WAN_BW_UP"

    # Generate bandwidth config for each bridge, in the engine's order
    local config_name up_bw prio
    for br in $(list_bridges); do
      case "$br" in
        br-lan|lan) config_name="LAN" ;;
        br-iot|iot) config_name="IOT" ;;
        br-guest|guest) config_name="GUEST" ;;
        tailscale0|tailscale) config_name="TAILSCALE" ;;
        br-*) config_name=$(echo "$br" | sed 's/br-//' | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
        *) config_name=$(echo "$br" | tr '[:lower:]' '[:upper:]' | tr '-' '_') ;;
      esac

      # Use stored bandwidth if available, otherwise default
      up_bw=$(get_config_value "QOS_${config_name}_BW_UP")
      prio=$(get_config_value "PRIOR_${config_name}")

      # Defaults are kbps, the same unit the config file and the engine use.
      [ -z "$up_bw" ] && {
        case "$config_name" in
          IOT|GUEST) up_bw=100000 ;;
          *) up_bw=200000 ;;
        esac
      }

      # Default priority: 1 for LAN/Tailscale, 2 for IoT, 3 for Guest/others
      if [ -z "$prio" ] || [ "$prio" = "skip" ]; then
        case "$config_name" in
          LAN|TAILSCALE) prio=1 ;;
          IOT) prio=2 ;;
          *) prio=3 ;;
        esac
      fi

      echo "QOS_${config_name}_BW_UP=${up_bw}"
      echo "QOS_PRIO_${config_name}=$prio"
    done

    echo "CAKE_ENABLE=1"
  }
}

write_config() {
  if [ "$DRY_RUN" = "1" ]; then
    emit_config
    log_info "dry run: the file above would be written to $CONF_FILE"
    return 0
  fi
  emit_config > "$CONF_FILE"
  chmod 644 "$CONF_FILE"
  echo "Wrote $CONF_FILE"
}

# ---------- Setup persistence ----------
setup_persistence() {
  [ "$PERSISTENT" != "1" ] && return 0
  log_info "Setting up persistence..."

  # rc.local
  if [ -f /etc/rc.local ]; then
    grep -q "glinet-vlan-qos.sh start" /etc/rc.local 2>/dev/null || {
      sed -i '/^exit 0$/d' /etc/rc.local 2>/dev/null || true
      printf '\n# VLAN QoS persistence\nif [ -x /usr/local/sbin/glinet-vlan-qos.sh ]; then\n  /usr/local/sbin/glinet-vlan-qos.sh start >/dev/null 2>&1 || true\nfi\n' >> /etc/rc.local
      log_info "Added to rc.local"
    }
  fi

  # sysupgrade protection
  mkdir -p /etc/sysupgrade.conf.d
  printf '/usr/local/sbin/glinet-vlan-qos.sh\n/etc/gl-qos-vlan.conf\n' > /etc/sysupgrade.conf.d/glinet-qos.conf
  log_info "Added to sysupgrade protection"

  # gl-switch.d hook
  mkdir -p /etc/gl-switch.d
  cat > /etc/gl-switch.d/vlan-qos.sh <<'HOOK'
#!/bin/sh
case "$1" in
  on|off|start) /usr/local/sbin/glinet-vlan-qos.sh start >/dev/null 2>&1 || true ;;
esac
HOOK
  chmod +x /etc/gl-switch.d/vlan-qos.sh
  log_info "Added to gl-switch.d"
}

usage() {
  cat <<EOF
glinet-vlan-qos-setup $VERSION - interactive setup for glinet-vlan-qos

Usage: $0 [options]

Options:
  --dry-run            print the config it would write, change nothing
  -y, --yes            non-interactive: take values from the environment
                       (QOS_MODE, QOS_MODEL, PERSISTENT, WAN_BW_UP)
  uninstall            stop shaping and remove the installed scripts
  -h, --help           this text
EOF
}

# ---------- Main ----------
# Defaults, but never over an environment value: -y mode is fed from the env.
: "${QOS_MODE:=qos}"
: "${QOS_MODEL:=}"
: "${PERSISTENT:=0}"
: "${WAN_BW_UP:=0}"
: "${DRY_RUN:=0}"
: "${NONINTERACTIVE:=0}"

# Filled in by ask()/read; named here so shellcheck can see them.
mode=""
m=""
p=""
pri=""
confirm=""
board=""

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      uninstall)
        if [ -x "$MAIN_SCRIPT" ]; then
          exec "$MAIN_SCRIPT" uninstall
        fi
        log_err "$MAIN_SCRIPT is not installed"
        exit 1
        ;;
      --dry-run) DRY_RUN=1 ;;
      -y|--yes|--non-interactive) NONINTERACTIVE=1 ;;
      -h|--help|help) usage; exit 0 ;;
      *) usage; exit 1 ;;
    esac
    shift
  done

  echo "GL.iNet Bandwidth QoS Setup Wizard"
  echo "===================================="

  if [ "$NONINTERACTIVE" = "1" ]; then
    QOS_MODE="${QOS_MODE:-qos}"
    QOS_MODEL="${QOS_MODEL:-$(detect_model)}"
    PERSISTENT="${PERSISTENT:-0}"
    WAN_BW_UP="${WAN_BW_UP:-100000}"
    case "$WAN_BW_UP" in ''|*[!0-9]*) log_err "WAN_BW_UP must be a number of kbps"; exit 1 ;; esac
    log_info "non-interactive: mode=$QOS_MODE model=$QOS_MODEL persistent=$PERSISTENT upload=$WAN_BW_UP"
  else
    select_mode
    select_model
    select_persistence
    select_priority
    select_bandwidth
  fi

  echo ""
  echo "=== Summary ==="
  echo "Mode: $QOS_MODE"
  echo "Model: $QOS_MODEL"
  echo "Persistent: $PERSISTENT"
  echo "WAN upload: ${WAN_BW_UP} kbps (ingress is not shaped)"

  if [ "$NONINTERACTIVE" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    confirm=y
  else
    ask confirm "Write config and apply? [y/N]: "
  fi
  case "$confirm" in
    y|Y|yes)
      write_config
      if [ "$DRY_RUN" != "1" ]; then
        setup_persistence
        echo "Run '$MAIN_SCRIPT start' to apply"
      fi
      exit 0
      ;;
    *)
      log_info "Cancelled"
      exit 0
      ;;
  esac
}

main "$@"
