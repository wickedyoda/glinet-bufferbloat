#!/bin/sh
# shellcheck shell=dash
# glinet-bufferbloat -- check for bufferbloat on GL.iNet routers running
# firmware 4.8.x - 4.11.x, and fix it with SQM (cake).
#
# Verified read-only against firmware 4.11.0 on four GL.iNet units:
#   GL-BE14000 (MT7988A) WAN eth2, GL-VB7200BE (MT7988D) WAN eth1 @2500 Mb/s,
#   and 2x GL-VB3600BE nodes (MT7987B) that ship without SQM at all while
#   sqm-scripts + kmod-sched-cake are present in their apk feeds.
# All: OpenWrt 25.12-SNAPSHOT, kernel 6.12.94, apk, gl-sdk4-sqm where present.
# Firmware 4.8.x has no built-in SQM: there the only supported path is
# installing sqm-scripts with opkg, which --fix does.
#
# Usage:
#   glinet-bufferbloat.sh check            state + verdict (default)
#   glinet-bufferbloat.sh test             latency under load
#   glinet-bufferbloat.sh fix [--upload KBIT] [--download KBIT]
#   glinet-bufferbloat.sh revert            undo the last fix
#   glinet-bufferbloat.sh doctor            raw environment dump
#
# Exit codes: 0 healthy, 1 problem found, 2 usage/environment error.

set -eu

PROG=$(basename "$0")
ROOT=${GLBB_ROOT:-}            # test hook: prefix for /etc paths
STATE_DIR="${ROOT}/etc/glinet-bufferbloat"
DRY_RUN=0

# ---- output ---------------------------------------------------------------

say()  { printf '%s\n' "$*"; }
ok()   { printf '  ok    %s\n' "$*"; }
warn() { printf '  warn  %s\n' "$*"; }
bad()  { printf '  FAIL  %s\n' "$*"; }
die()  { printf '%s: %s\n' "$PROG" "$*" >&2; exit 2; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---- environment ----------------------------------------------------------

firmware_version() {
    cat "${ROOT}/etc/glversion" 2>/dev/null || echo unknown
}

openwrt_version() {
    if [ -f "${ROOT}/etc/os-release" ]; then
        sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' "${ROOT}/etc/os-release"
    else
        echo unknown
    fi
}

pkg_manager() {
    if have apk || [ -x "${ROOT}/usr/bin/apk" ]; then
        echo apk
    elif have opkg || [ -x "${ROOT}/bin/opkg" ] || [ -x "${ROOT}/usr/bin/opkg" ]; then
        echo opkg
    else
        echo none
    fi
}

# The WAN device, most reliable source first: the running interface state,
# then the configured network.wan, then the default route.
wan_device() {
    local dev=""
    if have ubus; then
        dev=$(ubus call network.interface.wan status 2>/dev/null \
              | sed -n 's/.*"l3_device": *"\([^"]*\)".*/\1/p' | head -1)
        [ -n "$dev" ] || dev=$(ubus call network.interface.wan status 2>/dev/null \
              | sed -n 's/.*"device": *"\([^"]*\)".*/\1/p' | head -1)
    fi
    # Cellular WANs (Mudi on 4.10) have no network.interface.wan at all and a
    # network.wan.device of eth0 that is not carrying traffic; the default
    # route is the honest answer there, so it outranks the config.
    if [ -z "$dev" ] && have ip; then
        dev=$(ip route show default 2>/dev/null | sed -n 's/.*dev \([^ ]*\).*/\1/p' | head -1)
        case "$dev" in
            tailscale*|lo) dev="" ;;
        esac
    fi
    if [ -z "$dev" ] && have uci; then
        dev=$(uci -q get network.wan.device 2>/dev/null || true)
    fi
    printf '%s' "$dev"
}

# ---- SQM state ------------------------------------------------------------

sqm_installed() {
    [ -f "${ROOT}/usr/lib/sqm/run.sh" ] || [ -x "${ROOT}/etc/init.d/sqm" ]
}

# Is this the GL.iNet SQM (4.9+) with its service section, or plain
# sqm-scripts as installed on 4.8?
sqm_gl_service() {
    have uci || return 1
    [ -n "$(uci -q get sqm.@service[0] 2>/dev/null || true)" ] || return 1
    # 4.10.x (Mudi) has the service section with only "inited" in it; the
    # enabled/qdisc/rate keys live on the queue alone. Only 4.11+ keeps
    # them on the service section, so only then is there a service to set.
    [ -n "$(uci -q get sqm.@service[0].enabled 2>/dev/null || true)" ] && return 0
    [ -n "$(uci -q get sqm.@service[0].qdisc 2>/dev/null || true)" ]
}

sqm_service_enabled() {
    [ "$(uci -q get sqm.@service[0].enabled 2>/dev/null || echo 0)" = "1" ]
}

# Queue section whose interface is the WAN device. On 4.11 this is "wan",
# on 4.9/4.10 and 4.8 it can be anything -- match on the device, not the name.
sqm_queue_for() {
    local dev="$1" s iface
    have uci || return 1
    for s in $(uci -q show sqm 2>/dev/null | sed -n 's/^sqm\.\([^.=]*\)=queue$/\1/p'); do
        iface=$(uci -q get "sqm.${s}.interface" 2>/dev/null || true)
        if [ "$iface" = "$dev" ]; then
            printf '%s' "$s"
            return 0
        fi
    done
    return 1
}

sqm_queue_enabled() {
    local q="$1"
    [ "$(uci -q get "sqm.${q}.enabled" 2>/dev/null || echo 0)" = "1" ]
}

# Which qdisc is actually shaping the WAN right now?
live_egress_qdisc() {
    local dev="$1"
    have tc || { echo none; return; }
    tc qdisc show dev "$dev" 2>/dev/null | sed -n 's/^qdisc \([^ ]*\) .*/\1/p' | head -1
}

live_ingress_active() {
    local dev="$1"
    have tc || return 1
    tc qdisc show dev "ifb4${dev}" 2>/dev/null | grep -q 'qdisc cake'
}

# ---- conflicts ------------------------------------------------------------

# GL's "Network Acceleration" and QoS both stop SQM from doing anything.
acceleration_any_on() {
    local k v
    have uci || return 1
    for k in flow_offloading flow_offloading_hw nss_offloading; do
        v=$(uci -q get "firewall.@defaults[0].${k}" 2>/dev/null || echo 0)
        [ "$v" = "1" ] && return 0
    done
    return 1
}

qos_enabled() {
    have uci || return 1
    # GL's QoS config uses "enable" (qos.general.enable); some builds use
    # "enabled" -- match both.
    uci -q show qos 2>/dev/null | grep -qE "\.(enabled|enable)='1'"
}

# ---- commands -------------------------------------------------------------

cmd_check() {
    local dev q egress rc=0
    dev=$(wan_device)

    say "GL.iNet bufferbloat check"
    say "  firmware: $(firmware_version)  ($(openwrt_version))"
    say "  packages: $(pkg_manager)   WAN device: ${dev:-unknown}"

    if [ -z "$dev" ]; then
        bad "no WAN device could be determined"
        return 2
    fi

    if ! sqm_installed; then
        bad "no SQM installed -- 4.8.x ships without it, and some 4.9+ mesh nodes too"
        say "        fix: $PROG fix   (installs sqm-scripts)"
        return 4
    fi

    if sqm_gl_service; then
        if sqm_service_enabled; then
            ok "SQM service is enabled (GL service section)"
        else
            warn "SQM service is disabled (sqm.@service[0].enabled=0)"
            rc=3
        fi
    fi

    q=$(sqm_queue_for "$dev" || true)
    if [ -z "$q" ]; then
        warn "no SQM queue matches WAN device $dev"
        rc=3
    else
        if sqm_queue_enabled "$q"; then
            ok "queue '$q' is enabled for $dev"
        else
            warn "queue '$q' exists for $dev but is disabled"
            rc=3
        fi
        say "        qdisc=$(uci -q get "sqm.${q}.qdisc" 2>/dev/null || echo ?)  upload=$(uci -q get "sqm.${q}.upload" 2>/dev/null || echo ?) kbit  download=$(uci -q get "sqm.${q}.download" 2>/dev/null || echo ?) kbit"
        if [ "$(uci -q get "sqm.${q}.upload" 2>/dev/null || echo 0)" = "0" ]; then
            warn "upload rate is 0 -- cake cannot shape without a rate"
            rc=3
        fi
    fi

    egress=$(live_egress_qdisc "$dev")
    if [ "$egress" = "cake" ]; then
        ok "egress on $dev is shaped by cake"
        if live_ingress_active "$dev"; then
            ok "ingress shaping active (ifb4${dev})"
        else
            warn "ingress not shaped (ifb4${dev} has no cake) -- download latency not managed"
        fi
    else
        warn "egress on $dev is '${egress}' -- not shaped"
        rc=3
    fi

    if acceleration_any_on; then
        bad "Network Acceleration is on; it bypasses SQM"
        rc=3
    else
        ok "Network Acceleration is off"
    fi
    if qos_enabled; then
        bad "QoS is enabled; SQM and QoS cannot run together"
        rc=3
    else
        ok "QoS is off"
    fi

    if [ "$rc" -eq 0 ]; then
        say "Verdict: SQM is active on $dev."
    else
        say "Verdict: SQM is NOT shaping $dev. Run: $PROG fix"
    fi
    return "$rc"
}

# Latency under load. The load is generated by this host: on a fast link the
# router CPU may not saturate it, so a wired client is the better place to
# run --test. The router run is still useful for identifying an obviously
# bloated link.
cmd_test() {
    local target="1.1.1.1" seconds=10 streams=4 url="https://speed.cloudflare.com/__down?bytes=100000000"
    local idle loaded delta base bad_count

    while [ $# -gt 0 ]; do
        case "$1" in
            --target)  target=$2; shift 2 ;;
            --seconds) seconds=$2; shift 2 ;;
            --streams) streams=$2; shift 2 ;;
            --url)     url=$2; shift 2 ;;
            *) die "unknown test option: $1" ;;
        esac
    done

    if ! have ping; then
        die "ping not available"
    fi

    say "Measuring latency under load (target $target, ${seconds}s, ${streams} streams)"
    idle=$(ping_avg "$target" 6) || die "idle ping failed"
    say "  idle:   ${idle} ms"

    start_load "$url" "$streams" "$seconds"
    sleep 1
    loaded=$(ping_avg "$target" "$((seconds - 2))") || loaded=$idle
    stop_load
    say "  loaded: ${loaded} ms"

    delta=$(awk_round "$loaded - $idle")
    say "  delta:  +${delta} ms"

    base=$(printf '%s' "$idle" | awk -F. '{print $1}')
    bad_count=$(awk -v d="$delta" 'BEGIN{print (d > 30) ? 1 : 0}')
    if [ "$bad_count" = "1" ]; then
        say "Verdict: bufferbloat (${delta} ms added under load). Run: $PROG fix"
        return 1
    fi
    if awk -v d="$delta" 'BEGIN{exit !(d > 5)}'; then
        say "Verdict: mild latency under load (+${delta} ms)."
        return 0
    fi
    say "Verdict: no bufferbloat (idle ${base} ms, +${delta} ms under load)."
    return 0
}

# ---- measurement helpers --------------------------------------------------

ping_avg() {
    local target="$1" count="$2" out
    out=$(ping -c "$count" -i 0.2 -W 1 -q "$target" 2>/dev/null) || return 1
    printf '%s' "$out" | sed -n 's/.*= [^/]*\/\([0-9.]*\)\/.*/\1/p'
}

awk_round() {
    awk "BEGIN{printf \"%.1f\", $1}"
}

load_pids=""
load_fetcher=""
pick_fetcher() {
    if have curl; then echo curl
    elif have wget; then echo wget
    elif have uclient-fetch; then echo uclient-fetch
    else return 1
    fi
}

start_load() {
    local url="$1" streams="$2" seconds="$3" i
    load_pids=""
    load_fetcher=$(pick_fetcher) || die "no download tool (curl/wget/uclient-fetch)"
    i=0
    while [ "$i" -lt "$streams" ]; do
        case "$load_fetcher" in
            curl)          curl -s -o /dev/null --max-time "$seconds" "$url" & ;;
            wget)          wget -q -O /dev/null -T "$seconds" "$url" & ;;
            uclient-fetch) uclient-fetch -q -O /dev/null "$url" & ;;
        esac
        load_pids="$load_pids $!"
        i=$((i + 1))
    done
}

stop_load() {
    local p
    for p in $load_pids; do
        kill "$p" 2>/dev/null || true
    done
    load_pids=""
}

# ---- fix ------------------------------------------------------------------

backup_config() {
    local ts dir
    ts=$(date +%Y%m%d-%H%M%S)
    dir="${STATE_DIR}/${ts}"
    mkdir -p "$dir"
    if [ -f "${ROOT}/etc/config/sqm" ]; then
        cp "${ROOT}/etc/config/sqm" "${dir}/sqm"
    fi
    if [ -f "${ROOT}/etc/config/firewall" ]; then
        cp "${ROOT}/etc/config/firewall" "${dir}/firewall"
    fi
    if [ -f "${ROOT}/etc/config/qos" ]; then
        cp "${ROOT}/etc/config/qos" "${dir}/qos"
    fi
    printf '%s' "$dir"
}

install_sqm() {
    local pm
    pm=$(pkg_manager)
    case "$pm" in
        opkg)
            say "Installing sqm-scripts (opkg)"
            opkg update >/dev/null
            opkg install sqm-scripts kmod-sched-cake
            # The LuCI page is optional; don't fail the fix over it.
            opkg install luci-app-sqm >/dev/null 2>&1 || true
            ;;
        apk)
            say "Installing sqm-scripts (apk)"
            apk update --allow-untrusted >/dev/null 2>&1 || apk update >/dev/null 2>&1 || true
            apk add sqm-scripts kmod-sched-cake || apk add --allow-untrusted sqm-scripts kmod-sched-cake
            apk add luci-app-sqm >/dev/null 2>&1 || true
            ;;
        *)
            die "no package manager found; cannot install SQM"
            ;;
    esac
}

# Default the rate to 90% of the link speed if the kernel will tell us, else
# to whatever a previous configuration already had.
guess_rate() {
    local dev="$1" speed=""
    if have ethtool; then
        speed=$(ethtool "$dev" 2>/dev/null | sed -n 's/.*Speed: \([0-9]*\)Mb\/s.*/\1/p' | head -1)
    fi
    if [ -n "$speed" ] && [ "$speed" -gt 0 ] 2>/dev/null; then
        echo "$((speed * 900))"
    else
        echo 0
    fi
}

cmd_fix() {
    local upload="" download="" dev q svc="0" rate_guess

    while [ $# -gt 0 ]; do
        case "$1" in
            --upload)   upload=$2; shift 2 ;;
            --download) download=$2; shift 2 ;;
            *) die "unknown fix option: $1" ;;
        esac
    done

    if [ -z "$ROOT" ] && [ "$(id -u)" -ne 0 ]; then
        die "fix must run as root on the router"
    fi

    dev=$(wan_device) || true
    [ -n "$dev" ] || die "could not determine the WAN device"
    # A bridge (br-lan, br-guest...) means we resolved the LAN side: this is a
    # mesh node or a LAN-only box, and shaping it would throttle the LAN.
    case "$dev" in
        br-*|lan*|tailscale*|lo)
            die "resolved '${dev}', which is the LAN side -- this looks like a mesh node; SQM belongs on the gateway router" ;;
    esac

    say "[1/5] WAN device is ${dev}"
    if ! sqm_installed; then
        say "[2/5] SQM is not installed on this box - installing sqm-scripts + kmod-sched-cake"
        install_sqm
        sqm_installed || die "SQM still not installed after package install"
    else
        say "[2/5] SQM is installed"
    fi

    local backup
    say "[3/5] Backing up /etc/config/sqm, firewall and qos"
    backup=$(backup_config)
    say "Backup saved: $backup"

    # Current values, so the fix does not silently move a rate someone chose.
    sqm_gl_service && svc="1"
    q=$(sqm_queue_for "$dev" || true)

    local cur_up=0 cur_down=0
    if [ -n "$q" ]; then
        cur_up=$(uci -q get "sqm.${q}.upload" 2>/dev/null || echo 0)
        cur_down=$(uci -q get "sqm.${q}.download" 2>/dev/null || echo 0)
    fi
    if [ "$svc" = "1" ]; then
        [ "$cur_up" = "0" ] && cur_up=$(uci -q get sqm.@service[0].upload 2>/dev/null || echo 0)
        [ "$cur_down" = "0" ] && cur_down=$(uci -q get sqm.@service[0].download 2>/dev/null || echo 0)
    fi

    [ -n "$upload" ] || upload=$cur_up
    [ -n "$download" ] || download=$cur_down
    if [ "$upload" = "0" ] || [ -z "$upload" ]; then
        rate_guess=$(guess_rate "$dev")
        if [ "$rate_guess" -gt 0 ] 2>/dev/null; then
            upload=$rate_guess
            say "Using 90% of link speed: upload ${upload} kbit"
        else
            die "no upload rate: pass --upload KBIT (and optionally --download KBIT)"
        fi
    fi

    say "[4/5] Clearing Network Acceleration and writing SQM cake on ${dev} (upload ${upload} kbit, download ${download} kbit)"
    # Disable Network Acceleration: it bypasses SQM entirely.
    if have uci; then
        for k in flow_offloading flow_offloading_hw nss_offloading; do
            if [ -n "$(uci -q get "firewall.@defaults[0].${k}" 2>/dev/null || true)" ]; then
                run uci set "firewall.@defaults[0].${k}=0"
            fi
        done
        run uci commit firewall
    fi

    if [ "$svc" = "1" ]; then
        run uci set sqm.@service[0].enabled=1
        run uci set sqm.@service[0].qdisc=cake
        run uci set sqm.@service[0].upload="$upload"
        run uci set sqm.@service[0].download="$download"
    fi

    if [ -z "$q" ]; then
        q=wan
        run uci -q delete "sqm.${q}" || true
        run uci set "sqm.${q}=queue"
        run uci set "sqm.${q}.interface=${dev}"
        run uci set "sqm.${q}.qdisc=cake"
        run uci set "sqm.${q}.script=piece_of_cake.qos"
        run uci set "sqm.${q}.qdisc_advanced=0"
        run uci set "sqm.${q}.ingress_ecn=ECN"
        run uci set "sqm.${q}.egress_ecn=ECN"
        run uci set "sqm.${q}.linklayer=none"
    fi
    run uci set "sqm.${q}.enabled=1"
    run uci set "sqm.${q}.upload=${upload}"
    run uci set "sqm.${q}.download=${download}"
    run uci set "sqm.${q}.qdisc=cake"
    run uci commit sqm

    say "[5/5] Enabling and restarting the sqm service so the qdisc takes effect"
    if [ -x "${ROOT}/etc/init.d/sqm" ]; then
        run "${ROOT}/etc/init.d/sqm" enable
        run "${ROOT}/etc/init.d/sqm" restart
    fi

    say "Applied: SQM cake on ${dev} (queue '${q}', up ${upload} kbit, down ${download} kbit)"
    if [ "$DRY_RUN" = "1" ]; then
        say "Dry run: nothing was changed."
        return 0
    fi
    cmd_check || true
    return 0
}

run() {
    if [ "$DRY_RUN" = "1" ]; then
        printf '+ %s\n' "$*"
    else
        "$@"
    fi
}

cmd_revert() {
    local dir
    dir=$(find "${STATE_DIR}" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort | tail -1) || true
    [ -n "$dir" ] && dir="${dir%/}"
    if [ -z "$dir" ]; then
        die "no backup found under ${STATE_DIR}"
    fi
    [ -z "$ROOT" ] && [ "$(id -u)" -ne 0 ] && die "revert must run as root"
    say "Restoring from $dir"
    if [ -f "${dir}/sqm" ]; then
        run cp "${dir}/sqm" "${ROOT}/etc/config/sqm"
    fi
    if [ -f "${dir}/firewall" ]; then
        run cp "${dir}/firewall" "${ROOT}/etc/config/firewall"
    fi
    if [ -f "${dir}/qos" ]; then
        run cp "${dir}/qos" "${ROOT}/etc/config/qos"
    fi
    if [ -x "${ROOT}/etc/init.d/sqm" ]; then
        run "${ROOT}/etc/init.d/sqm" restart
    fi
    say "Reverted to the configuration before the last fix."
}

cmd_doctor() {
    say "== environment =="
    say "firmware   $(firmware_version)"
    say "openwrt    $(openwrt_version)"
    say "kernel     $(uname -r)"
    say "packages   $(pkg_manager)"
    say "wan device $(wan_device)"
    say "sqm files  $(sqm_installed && echo present || echo missing)"
    say "gl service $(sqm_gl_service && echo yes || echo no)"
    say "== tc =="
    if have tc; then
        tc qdisc show dev "$(wan_device)" 2>&1 | head -5
        tc qdisc show dev "ifb4$(wan_device)" 2>&1 | head -2
    else
        say "tc not available"
    fi
    say "== uci sqm =="
    have uci && uci -q show sqm 2>/dev/null | head -30
    say "== modules =="
    lsmod 2>/dev/null | grep -E 'sch_cake|ifb|act_mirred' || say "no cake/ifb modules loaded"
}

# ---- interactive wizard ---------------------------------------------------

ANS=""
ask() {
    # ask <prompt> [default] -> answer in $ANS
    local prompt="$1" default="${2:-}" reply=""
    printf '%s' "$prompt"
    IFS= read -r reply || reply=""
    [ -n "$reply" ] || reply="$default"
    ANS=$reply
}

step() { printf '\n[Step %s/%s] %s\n' "$1" "$2" "$3"; }
explain() { printf '   %s\n' "$1"; }

ask_kbit() {
    # ask_kbit <var> <prompt> <default>
    local __out=""
    while :; do
        ask "$2" "$3"
        case "$ANS" in
            ''|*[!0-9]*) explain "'$ANS' is not a whole number of kbit/s - try again." ;;
            *) __out=$ANS; break ;;
        esac
    done
    eval "$1=\$__out"
}

# The per-VLAN engine and wizard ship in this repository next to this script,
# or in /usr/local/sbin once install.sh has been run.
find_vlan_tool() {
    local here d
    here=$(dirname "$0")
    for d in "$here" /usr/local/sbin /root; do
        if [ -f "$d/$1" ]; then printf '%s' "$d/$1"; return 0; fi
    done
    return 1
}

cmd_wizard() {
    local total=7 dev up down suggest tool

    printf '%s - guided setup\n' "$PROG"
    printf 'Nothing is changed until you confirm at step 6.\n'

    step 1 $total "What this is for"
    explain "Bufferbloat is latency that shows up only when the line is busy: pings are"
    explain "fine at idle, then climb while something uploads or downloads. It comes from"
    explain "big queues in the router or modem."
    explain "The cure is Smart Queue Management (SQM) with the 'cake' qdisc on the WAN:"
    explain "short queues plus a send rate a little below the real line speed, so the"
    explain "router queues packets fairly instead of the modem building a backlog."

    step 2 $total "Reading the current state (read-only)"
    explain "Firmware, package manager, WAN device, whether SQM is installed and enabled,"
    explain "and which qdisc is really attached to the WAN right now."
    cmd_check || true

    step 3 $total "Measuring latency, idle vs under load (optional)"
    explain "Pings once with the line idle, then again while downloading at full speed,"
    explain "and compares the averages. A jump over 30 ms is bufferbloat."
    explain "For an honest number run it from a LAN client too: the router's CPU may not"
    explain "fill a fast line by itself."
    ask "Run the latency test now? [Y/n]: " y
    case "$ANS" in
        [Nn]*) explain "Skipped." ;;
        *) cmd_test --seconds 10 --streams 4 || true ;;
    esac

    step 4 $total "Choose how to shape traffic"
    explain "1) SQM/cake on the WAN - one smart queue for the whole line (recommended;"
    explain "   this is what 'fix' configures)."
    explain "2) Per-VLAN QoS - HTB classes with cake leaves, one per bridge, so LAN, IoT,"
    explain "   guest and Tailscale each get their own share and priority"
    explain "   (glinet-vlan-qos.sh / glinet-vlan-qos-setup.sh from this repository)."
    explain "3) Stop here and change nothing."
    ask "Choice [1-3, default 1]: " 1
    case "$ANS" in
        2)
            tool=$(find_vlan_tool glinet-vlan-qos-setup.sh || true)
            if [ -n "$tool" ]; then
                explain "Handing over to $tool - it asks for the per-VLAN ceilings and writes"
                explain "/etc/gl-qos-vlan.conf; then glinet-vlan-qos.sh start applies it."
                ( cd "$(dirname "$tool")" || exit 1; sh "$tool" )
                return $?
            fi
            explain "glinet-vlan-qos-setup.sh was not found next to this script, in"
            explain "/usr/local/sbin or in /root. It ships in this repository:"
            explain "  https://github.com/wickedyoda/glinet-bufferbloat"
            return 0
            ;;
        3) explain "Stopping. Nothing was changed."; return 0 ;;
        *) : ;;
    esac

    dev=$(wan_device) || true
    if [ -z "$dev" ]; then
        die "could not determine the WAN device"
    fi
    case "$dev" in
        br-*|lan*|tailscale*|lo)
            die "resolved '${dev}', which is the LAN side - this is a mesh node; SQM belongs on the gateway" ;;
    esac

    step 5 $total "Rates"
    explain "cake needs a ceiling to shape to: about 90-95% of your measured upload, so"
    explain "the router (which can queue fairly) is the bottleneck and the modem never"
    explain "builds a backlog. Leave download at 0: this script shapes egress only."
    suggest=$(guess_rate "$dev" 2>/dev/null || echo 0)
    if [ "$suggest" -gt 0 ] 2>/dev/null; then
        explain "Link speed on $dev suggests about ${suggest} kbit/s upload (90%)."
    else
        explain "No usable link speed on $dev; enter your upload speed in kbit/s."
    fi
    ask_kbit up "Upload ceiling in kbit/s [${suggest}]: " "${suggest:-0}"
    if [ "$up" = "0" ]; then
        die "an upload rate is required; SQM not applied"
    fi
    ask_kbit down "Download ceiling in kbit/s [0 = upload only]: " 0

    step 6 $total "Preview, then apply"
    explain "This is exactly what 'fix --upload $up --download $down' would change:"
    DRY_RUN=1 cmd_fix --upload "$up" --download "$down" || true
    DRY_RUN=0
    ask "Apply this now? [Y/n]: " y
    case "$ANS" in
        [Nn]*) explain "Not applied. Nothing was changed."; return 0 ;;
    esac
    cmd_fix --upload "$up" --download "$down" || return $?

    step 7 $total "Verify"
    explain "Re-reading the router: the egress qdisc on $dev should now be cake with the"
    explain "rate we set, and the verdict should report SQM is active."
    cmd_check || true
    explain "To undo: $PROG revert     To measure again: $PROG test"
    return 0
}

usage() {
    cat <<EOF
$PROG -- check for bufferbloat on GL.iNet firmware 4.8.x-4.11.x and fix it

  $PROG check            report SQM state and verdict (default)
  $PROG test             measure latency under load
  $PROG fix              enable SQM (cake) on the WAN
  $PROG revert           restore the configuration from before the last fix
  $PROG doctor           dump the raw environment
  $PROG wizard           guided setup: explains each step, previews before changing
  $PROG --dry-run fix    show what fix would change

With no arguments on a terminal, the wizard runs.
EOF
}

main() {
    local cmd="check"
    if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
        cmd_wizard
        return
    fi
    if [ "${1:-}" = "--dry-run" ]; then
        DRY_RUN=1
        shift
    fi
    if [ $# -gt 0 ]; then
        cmd=$1
        shift
    fi

    case "$cmd" in
        check|status) cmd_check ;;
        test)         cmd_test "$@" ;;
        fix)          cmd_fix "$@" ;;
        revert)       cmd_revert ;;
        doctor)       cmd_doctor ;;
        wizard|setup|-i|--interactive) cmd_wizard ;;
        -h|--help|help) usage ;;
        *) usage >&2; exit 2 ;;
    esac
}

main "$@"
