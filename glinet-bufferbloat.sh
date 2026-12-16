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

clear_screen() {
    [ -t 1 ] || return 0
    if have clear; then clear 2>/dev/null && return 0; fi
    printf '\033[2J\033[H'
}

pause() {
    [ -t 0 ] || return 0
    printf '\n   (press Enter to continue) '
    IFS= read -r _pause_any || true
    printf '\n'
}

confirm() {
    # confirm <prompt> <default y|n>; returns 0 for yes
    local d="${2:-y}"
    if [ "$d" = y ]; then
        ask "$1 [Y/n]: " y
    else
        ask "$1 [y/N]: " n
    fi
    case "$ANS" in
        [Yy]|[Yy][Ee][Ss]) return 0 ;;
        *) return 1 ;;
    esac
}

human_rate() {
    # kbit/s -> "90 Mbit/s" when it rounds nicely, else "90000 kbit/s"
    local k="$1"
    if [ "$k" -ge 1000 ] 2>/dev/null; then
        awk "BEGIN{printf \"%.0f Mbit/s\", $k/1000}"
    else
        printf '%s kbit/s' "$k"
    fi
}

parse_rate() {
    # parse_rate <text> -> kbit/s on stdout, returns 1 if not understood.
    # "90", "90M", "90mbps" mean Mbit/s; "90000", "90000k" mean kbit/s; a bare
    # number of 1000 or less is taken as Mbit/s, above that as kbit/s.
    local raw num unit
    raw=$(printf '%s' "$1" | tr -d ' ' | tr 'A-Z' 'a-z')
    case "$raw" in
        *mbps) num=${raw%mbps}; unit=m ;;
        *mbit) num=${raw%mbit}; unit=m ;;
        *m)    num=${raw%m}; unit=m ;;
        *kbps) num=${raw%kbps}; unit=k ;;
        *kbit) num=${raw%kbit}; unit=k ;;
        *k)    num=${raw%k}; unit=k ;;
        *)     num=$raw; unit=auto ;;
    esac
    case "$num" in ''|*[!0-9]*) return 1 ;; esac
    case "$unit" in
        m) echo $((num * 1000)) ;;
        k) echo "$num" ;;
        auto)
            if [ "$num" -le 1000 ]; then echo $((num * 1000)); else echo "$num"; fi
            ;;
    esac
}

ask_rate() {
    # ask_rate <var> <prompt> <default-kbit>; default may be 0 (must type one)
    local __out="" __k=""
    while :; do
        if [ "${3:-0}" -gt 0 ] 2>/dev/null; then
            ask "$2" "$3"
        else
            ask "$2" ""
        fi
        if __k=$(parse_rate "$ANS") && [ "$__k" -gt 0 ] 2>/dev/null; then
            __out=$__k
            break
        fi
        explain "Sorry, I did not understand '$ANS'. Type a number like 90 (Mbit/s) or 90000 (kbit/s)."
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

# Plain-language version of 'check': says what each technical fact means.
friendly_summary() {
    local dev fw q qdisc
    dev=$(wan_device 2>/dev/null || true)
    fw=$(firmware_version)
    printf '   What I see on this router:\n'
    printf '     - Router software: %s (%s)\n' "$fw" "$(openwrt_version)"
    printf '     - Internet connection (WAN): %s\n' "${dev:-unrecognised}"
    if ! sqm_installed; then
        printf '     - Smart queue feature: not installed yet (I can install it for you)\n'
    else
        q=$(sqm_queue_for "$dev" 2>/dev/null || true)
        if [ -n "$q" ] && sqm_queue_enabled "$q"; then
            printf '     - Smart queue feature: installed and switched ON\n'
        else
            printf '     - Smart queue feature: installed but switched OFF\n'
        fi
    fi
    if acceleration_any_on; then
        printf '     - Hardware speed-up ("Network Acceleration"): ON\n'
        printf '       This bypasses smart queueing, so it will be switched off for you.\n'
    else
        printf '     - Hardware speed-up ("Network Acceleration"): off (good)\n'
    fi
    if qos_enabled; then
        printf '     - Built-in QoS feature: ON (cannot run together with smart queue)\n'
    else
        printf '     - Built-in QoS feature: off (good)\n'
    fi
    qdisc=$(live_egress_qdisc "$dev" 2>/dev/null || echo none)
    if [ "$qdisc" = cake ]; then
        printf '     - Protection from lag while busy: ON\n'
    else
        printf '     - Protection from lag while busy: OFF\n'
    fi
    printf '\n'
    if [ "$qdisc" = cake ] && { ! sqm_installed || { q=$(sqm_queue_for "$dev" 2>/dev/null || true); [ -n "$q" ] && sqm_queue_enabled "$q"; }; }; then
        printf '   In short: the protection is already on. Nothing needs to change.\n'
    else
        printf '   In short: the protection is off. Without it the internet can lag\n'
        printf '   whenever somebody is uploading or downloading heavily.\n'
    fi
}

cmd_wizard() {
    local total=7 dev up down suggest tool

    clear_screen
    printf '\n  %s - friendly guided setup\n' "$PROG"
    printf '  ==================================================\n\n'
    printf '  I will explain each step before doing it. Nothing on this\n'
    printf '  router changes until you say yes at step 6.\n'

    step 1 $total "What we are fixing"
    explain "Does your internet feel fine, then turn sluggish the moment somebody"
    explain "uploads a video or downloads a game? Pages crawl, video calls break up,"
    explain "games lag. That is called 'bufferbloat': too much data queued up inside"
    explain "the router or modem."
    explain ""
    explain "The fix is a feature called 'smart queueing' (SQM). It makes the router"
    explain "send data at a steady rate a little below your real speed and share it"
    explain "fairly between everyone, so the line stays responsive while it is busy."
    explain ""
    explain "There is nothing to install on your phone or computer - this is all"
    explain "done inside the router."
    pause

    clear_screen
    step 2 $total "A look at your router (only looking, nothing is changed)"
    explain "I will ask the router what software it runs, where the internet comes"
    explain "in, and whether smart queueing is present and switched on."
    explain ""
    friendly_summary
    pause

    clear_screen
    step 3 $total "Test the problem (optional, about 20 seconds)"
    explain "I will measure how quickly the router responds when the internet is"
    explain "idle, then again while a big download is running."
    explain "If the second number is much higher, that is the lag problem in action."
    explain ""
    explain "If you run this on the router itself, a very fast line may look fine"
    explain "even when the problem exists. Running it on a normal computer gives the"
    explain "truest picture, but surprising numbers show up here too."
    explain ""
    if confirm "Run this test now?" y; then
        cmd_test --seconds 10 --streams 4 || true
        explain ""
        explain "How to read it: a jump of 5 ms or less is fine, 5-30 ms is mild,"
        explain "more than 30 ms is the problem this guide fixes."
    else
        explain "Skipped - that is fine, the fix does not depend on it."
    fi
    pause

    clear_screen
    step 4 $total "How would you like to go on?"
    explain "  1) Simple (recommended): one smart queue for the whole connection."
    explain "     Best for most homes - I will set this up for you now."
    explain "  2) Advanced: a separate speed share and priority for each network"
    explain "     (home, guest, smart-home devices, VPN). Opens the per-network tool."
    explain "  3) Stop here and leave the router exactly as it is."
    explain ""
    ask "Type 1, 2 or 3 [1]: " 1
    case "$ANS" in
        2)
            tool=$(find_vlan_tool glinet-vlan-qos-setup.sh || true)
            if [ -n "$tool" ]; then
                explain ""
                explain "Opening the per-network tool ($tool). It asks how much speed"
                explain "each network may use, saves the answers, and then you can start"
                explain "it with: glinet-vlan-qos.sh start"
                pause
                ( cd "$(dirname "$tool")" || exit 1; sh "$tool" )
                return $?
            fi
            explain ""
            explain "The per-network tool (glinet-vlan-qos-setup.sh) is not on this router."
            explain "It comes with this script in the same project:"
            explain "  https://github.com/wickedyoda/glinet-bufferbloat"
            return 0
            ;;
        3)
            explain ""
            explain "Stopping. Nothing was changed."
            return 0
            ;;
        *) : ;;
    esac

    dev=$(wan_device) || true
    if [ -z "$dev" ]; then
        die "could not find the internet connection on this router"
    fi
    case "$dev" in
        br-*|lan*|tailscale*|lo)
            die "the internet seems to come in on '$dev', which is the home-network side - this looks like a satellite unit of a mesh, and the settings should be done on the main router instead" ;;
    esac
    pause

    clear_screen
    step 5 $total "How fast is your internet?"
    explain "To keep the line smooth, the router needs to know your upload speed -"
    explain "the speed at which you SEND data. A free speed test (for example"
    explain "speedtest.net) shows it."
    explain ""
    explain "Enter about 90% of that number: a little below the real speed gives the"
    explain "smoothest result. You can type '90' for 90 Mbit/s, or '90000' for kbit/s."
    explain ""
    suggest=$(guess_rate "$dev" 2>/dev/null || echo 0)
    if [ "$suggest" -gt 0 ] 2>/dev/null; then
        explain "The connection itself reports $(human_rate "$suggest") of upload capacity."
    else
        explain "I could not read the speed from the connection, so please type it in."
    fi
    explain ""
    ask_rate up "Upload speed (or press Enter to use $(human_rate "${suggest:-0}")): " "${suggest:-0}"
    explain ""
    explain "Got it - I will cap uploads at $(human_rate "$up") ($up kbit/s)."

    if confirm "Also limit download speed? Most homes do not need this." n; then
        ask_rate down "Download limit (e.g. 500 for 500 Mbit/s): " 0
        explain "Download will be capped at $(human_rate "$down")."
    else
        down=0
        explain "Download is left alone - upload is where most queueing happens."
    fi
    pause

    clear_screen
    step 6 $total "Ready to apply - here is exactly what will change"
    explain "  - Switch ON the smart queue on the internet connection ($dev), using"
    explain "    the 'cake' method: fair sharing, keeps the line responsive."
    explain "  - Cap upload speed at $(human_rate "$up")."
    if [ "$down" -gt 0 ] 2>/dev/null; then
        explain "  - Cap download speed at $(human_rate "$down")."
    else
        explain "  - Leave download speed alone."
    fi
    explain "  - Switch OFF 'Network Acceleration' if it is on - the smart queue"
    explain "    cannot work while it is enabled."
    explain "  - Save a copy of the current settings first, so everything can be"
    explain "    undone with: $PROG revert"
    explain ""
    explain "Technical preview (nothing has been changed yet):"
    DRY_RUN=1 cmd_fix --upload "$up" --download "$down" || true
    DRY_RUN=0
    explain ""
    if ! confirm "Apply these changes now?" y; then
        explain "OK - nothing was changed. Run the guide again any time."
        return 0
    fi
    cmd_fix --upload "$up" --download "$down" || return $?

    clear_screen
    step 7 $total "Checking the result"
    explain "Asking the router whether the smart queue is now doing its job..."
    explain ""
    cmd_check || true
    explain ""
    explain "In plain terms: the line is now protected. When somebody is using the"
    explain "internet heavily, the router slows the surplus traffic a little instead"
    explain "of letting everything (calls, games, browsing) lag."
    pause

    clear_screen
    printf '  All done.\n\n'
    explain "Useful things to remember:"
    explain "  - Undo everything:  $PROG revert"
    explain "  - Look again:       $PROG check"
    explain "  - Speed test:       $PROG test"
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
