#!/bin/sh
# sandbox.sh -- exercise glinet-bufferbloat.sh against a fake GL.iNet router.
#
# No real router is touched: uci, tc, ubus, ip, ping and the package manager
# are stubs, /etc lives under GLBB_ROOT, and the init script writes tc state.
# Proves the decisions the script makes -- what it reports, what it writes, and
# that revert puts the configuration back.

# shellcheck shell=dash
set -eu

HERE=$(cd "$(dirname "$0")/.." && pwd)
SUT="$HERE/glinet-bufferbloat.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
nope() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

rc=0
out=""
run() {
    rc=0
    out=$(GLBB_ROOT="$E" PATH="$STUBS:$E/usr/bin:$E/bin:/usr/bin:/bin" "$@" 2>&1) || rc=$?
}
expect_rc() {
    if [ "$rc" = "$2" ]; then ok "$1"; else nope "$1 (rc=$rc want $2)"; printf '%s\n' "$out" | sed 's/^/      /' | head -12; fi
}
expect_word() {
    if printf '%s' "$out" | grep -qF -- "$2"; then ok "$1"; else nope "$1 (missing: $2)"; printf '%s\n' "$out" | sed 's/^/      /' | head -12; fi
}
expect_not_word() {
    if printf '%s' "$out" | grep -qF -- "$2"; then nope "$1 (found: $2)"; else ok "$1"; fi
}
run_pipe() {
    _input=$1; shift
    rc=0
    out=$(printf "$_input" | GLBB_ROOT="$E" PATH="$STUBS:$E/usr/bin:$E/bin:/usr/bin:/bin" "$@" 2>&1) || rc=$?
}
db_get() { awk -F= -v k="$1" '$1==k {print substr($0, length(k)+2); exit}' "$E/uci.db" 2>/dev/null; }

# ---- stubs ----------------------------------------------------------------

STUBS="$WORK/bin"
mkdir -p "$STUBS"

cat > "$STUBS/uci" <<'STUB'
#!/bin/sh
DB="$GLBB_UCI_DB"
q=0
if [ "${1:-}" = "-q" ]; then q=1; shift; fi
cmd=${1:-}
if [ $# -gt 0 ]; then shift; fi
case "$cmd" in
  get)
    key=$1
    if ! awk -F= -v k="$key" '$1==k {f=1} END{exit !f}' "$DB"; then
        [ "$q" = 1 ] || echo "uci: Entry not found" >&2
        exit 1
    fi
    awk -F= -v k="$key" '$1==k {print substr($0, length(k)+2); exit}' "$DB"
    ;;
  set)
    kv=$1
    key=${kv%%=*}; val=${kv#*=}
    awk -F= -v k="$key" '$1!=k' "$DB" > "$DB.tmp"
    printf '%s=%s\n' "$key" "$val" >> "$DB.tmp"
    mv "$DB.tmp" "$DB"
    ;;
  delete)
    key=$1
    awk -F= -v k="$key" '$1!=k' "$DB" > "$DB.tmp"
    mv "$DB.tmp" "$DB"
    ;;
  commit)
    cp "$DB" "${GLBB_ROOT}/etc/config/${1:-sqm}"
    ;;
  show)
    awk -F= -v p="$1." '
      index($0, p)==1 {
        k=$1
        v=substr($0, length(k)+2)
        split(k, parts, ".")
        if (length(parts)==2) printf "%s=%s\n", k, v
        else printf "%s=\047%s\047\n", k, v
      }' "$DB"
    ;;
esac
STUB

cat > "$STUBS/tc" <<'STUB'
#!/bin/sh
dev=$4
state=$(cat "$GLBB_TC_STATE" 2>/dev/null || echo noqueue)
case "$dev" in
  ifb*) echo "qdisc noqueue 0: dev $dev root refcnt 2" ;;
  *)
    if [ "$state" = cake ]; then
        echo "qdisc cake 8001: dev $dev root refcnt 2 bandwidth 90Mbit besteffort"
    else
        echo "qdisc noqueue 0: dev $dev root refcnt 2"
    fi
    ;;
esac
STUB

cat > "$STUBS/ubus" <<'STUB'
#!/bin/sh
if [ "${GLBB_UBUS_WAN:-eth2}" = none ]; then
    echo "Command failed: Not found"
    exit 1
fi
printf '{"up":true,"l3_device":"%s","device":"%s","proto":"dhcp"}\n' "${GLBB_UBUS_WAN:-eth2}" "${GLBB_UBUS_WAN:-eth2}"
STUB

cat > "$STUBS/ip" <<'STUB'
#!/bin/sh
echo "default via 192.168.1.1 dev ${GLBB_DEFAULT_DEV:-eth2} proto dhcp src 192.168.1.2 metric 10"
STUB

cat > "$STUBS/ping" <<'STUB'
#!/bin/sh
if [ -f "$GLBB_LOAD_MARK" ]; then
    echo "rtt min/avg/max/mdev = 0.045/12.500/14.000/0.500 ms"
else
    echo "rtt min/avg/max/mdev = 0.045/4.500/5.000/0.200 ms"
fi
STUB

cat > "$STUBS/curl" <<'STUB'
#!/bin/sh
touch "$GLBB_LOAD_MARK"
sleep 30
STUB

chmod +x "$STUBS"/*

PKG_STUB="$WORK/pkg-stub"
cat > "$PKG_STUB" <<'STUB'
#!/bin/sh
name=$(basename "$0")
echo "$name $*" >> "$GLBB_PKG_LOG"
case "$*" in
  *add*sqm-scripts*|*install*sqm-scripts*)
    mkdir -p "$GLBB_ROOT/usr/lib/sqm" "$GLBB_ROOT/etc/init.d" "$GLBB_ROOT/etc/config"
    : > "$GLBB_ROOT/usr/lib/sqm/run.sh"
    cp "$GLBB_INIT_TEMPLATE" "$GLBB_ROOT/etc/init.d/sqm"
    chmod +x "$GLBB_ROOT/etc/init.d/sqm"
    ;;
esac
STUB
chmod +x "$PKG_STUB"

INIT_TEMPLATE="$WORK/init-sqm"
cat > "$INIT_TEMPLATE" <<'STUB'
#!/bin/sh
echo "sqm $*" >> "$GLBB_SQM_INIT_LOG"
if [ "$1" = "restart" ]; then
    if [ "$(uci -q get sqm.wan.enabled 2>/dev/null || echo 0)" = "1" ]; then
        echo cake > "$GLBB_TC_STATE"
    else
        echo noqueue > "$GLBB_TC_STATE"
    fi
fi
STUB
chmod +x "$INIT_TEMPLATE"

GLBB_INIT_TEMPLATE="$INIT_TEMPLATE"
export GLBB_UCI_DB GLBB_TC_STATE GLBB_SQM_INIT_LOG GLBB_PKG_LOG GLBB_INIT_TEMPLATE GLBB_ROOT

# ---- fake router ----------------------------------------------------------

new_env() {
    variant=$1
    E="$WORK/$variant"
    mkdir -p "$E/etc/config" "$E/etc/init.d" "$E/usr/lib/sqm" "$E/usr/bin" "$E/bin"
    echo "4.11.0" > "$E/etc/glversion"
    echo 'PRETTY_NAME="OpenWrt 25.12-SNAPSHOT"' > "$E/etc/os-release"
    DB="$E/uci.db"
    : > "$DB"
    echo "firewall.@defaults[0].flow_offloading=0" >> "$DB"
    echo "firewall.@defaults[0].flow_offloading_hw=0" >> "$DB"
    echo "firewall.@defaults[0].nss_offloading=0" >> "$DB"

    if [ "$variant" = "mudi" ]; then
        echo "4.10.4" > "$E/etc/glversion"
        echo 'PRETTY_NAME="OpenWrt 23.05.4"' > "$E/etc/os-release"
        cp "$PKG_STUB" "$E/bin/opkg"
        cp "$INIT_TEMPLATE" "$E/etc/init.d/sqm"; chmod +x "$E/etc/init.d/sqm"
        : > "$E/usr/lib/sqm/run.sh"
        {
          echo "sqm.eth1=queue"
          echo "sqm.eth1.enabled=0"
          echo "sqm.eth1.interface=br-lan"
          echo "sqm.eth1.upload=0"
          echo "sqm.eth1.download=0"
          echo "sqm.eth1.qdisc=cake"
          echo "sqm.eth1.script=piece_of_cake.qos"
          echo "sqm.@service[0]=service"
          echo "sqm.@service[0].inited=1"
          echo "network.wan.device=eth0"
        } >> "$DB"
        echo noqueue > "$E/tc.state"
        cp "$DB" "$E/etc/config/sqm"
        return 0
    fi

    if [ "$variant" = "48" ]; then
        echo "4.8.2" > "$E/etc/glversion"
        echo 'PRETTY_NAME="OpenWrt 23.05.5"' > "$E/etc/os-release"
        cp "$PKG_STUB" "$E/bin/opkg"
        rm -rf "$E/usr/lib/sqm" "$E/etc/init.d/sqm"
        cp "$DB" "$E/etc/config/sqm"
        return 0
    fi

    cp "$PKG_STUB" "$E/usr/bin/apk"
    case "$variant" in
      enabled|disabled|acceleration)
        cp "$INIT_TEMPLATE" "$E/etc/init.d/sqm"; chmod +x "$E/etc/init.d/sqm"
        : > "$E/usr/lib/sqm/run.sh"
        ;;
      nosqm)
        rm -rf "$E/usr/lib/sqm" "$E/etc/init.d/sqm"
        ;;
    esac

    if [ "$variant" != "nosqm" ]; then
        echo "sqm.@service[0]=service" >> "$DB"
        echo "sqm.@service[0].qdisc=cake" >> "$DB"
        echo "sqm.@service[0].upload=987000" >> "$DB"
        echo "sqm.@service[0].download=893000" >> "$DB"
        echo "sqm.wan=queue" >> "$DB"
        echo "sqm.wan.interface=eth2" >> "$DB"
        echo "sqm.wan.qdisc=cake" >> "$DB"
        case "$variant" in
          enabled)
            echo "sqm.@service[0].enabled=1" >> "$DB"
            echo "sqm.wan.enabled=1" >> "$DB"
            echo "sqm.wan.upload=987000" >> "$DB"
            echo "sqm.wan.download=893000" >> "$DB"
            echo cake > "$E/tc.state"
            ;;
          disabled)
            echo "sqm.@service[0].enabled=0" >> "$DB"
            echo "sqm.wan.enabled=0" >> "$DB"
            echo "sqm.wan.upload=987000" >> "$DB"
            echo "sqm.wan.download=893000" >> "$DB"
            echo noqueue > "$E/tc.state"
            ;;
          acceleration)
            echo "sqm.@service[0].enabled=1" >> "$DB"
            echo "sqm.wan.enabled=1" >> "$DB"
            echo "sqm.wan.upload=90000" >> "$DB"
            echo "sqm.wan.download=0" >> "$DB"
            awk -F= 'BEGIN{OFS="="} $1=="firewall.@defaults[0].flow_offloading"{$2=1} {print}' "$DB" > "$DB.t"
            mv "$DB.t" "$DB"
            echo noqueue > "$E/tc.state"
            ;;
        esac
        cp "$DB" "$E/etc/config/sqm"
    fi
}

# ---- 1. check: disabled ---------------------------------------------------

new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
export GLBB_SQM_INIT_LOG="$WORK/init.log" GLBB_PKG_LOG="$WORK/pkg.log"
run "$SUT" check
expect_rc "check: disabled SQM exits 3" 3
expect_word "check: reports queue disabled" "but is disabled"
expect_word "check: names the unshaped qdisc" "not shaped"

# ---- 2. check: enabled and shaping ---------------------------------------

new_env enabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run "$SUT" check
expect_rc "check: shaping SQM exits 0" 0
expect_word "check: egress shaped by cake" "shaped by cake"
expect_word "check: verdict active" "SQM is active"

# ---- 3. check: acceleration conflict -------------------------------------

new_env acceleration
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run "$SUT" check
expect_rc "check: acceleration conflict exits 3" 3
expect_word "check: flags Network Acceleration" "Network Acceleration is on"

# ---- 3b. check: GL QoS enabled via qos.general.enable --------------------

new_env disabled
echo "qos.general=qos" >> "$E/uci.db"
echo "qos.general.enable=1" >> "$E/uci.db"
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run "$SUT" check
expect_rc "check: QoS enable=1 exits 3" 3
expect_word "check: flags GL QoS via enable key" "QoS is enabled; SQM and QoS"

# ---- 3c. Mudi 4.10.4: no wan interface, cellular default route -----------

new_env mudi
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
export GLBB_UBUS_WAN=none GLBB_DEFAULT_DEV=rmnet_data0
run "$SUT" check
expect_rc "mudi: check exits 3" 3
expect_word "mudi: WAN device from the default route" "WAN device: rmnet_data0"
expect_not_word "mudi: no service-section-enabled claim" "@service[0].enabled=0"
expect_word "mudi: says no queue matches the cellular device" "no SQM queue matches WAN device rmnet_data0"

run "$SUT" fix --upload 20000
expect_rc "mudi: fix exits 0" 0
[ "$(db_get sqm.wan.interface)" = "rmnet_data0" ] && ok "mudi: wan queue bound to rmnet_data0" || nope "mudi: wan queue interface is $(db_get sqm.wan.interface)"
[ "$(db_get sqm.wan.upload)" = "20000" ] && ok "mudi: upload rate written" || nope "mudi: upload rate is $(db_get sqm.wan.upload)"
if grep -q 'sqm.@service\[0\].enabled' "$E/uci.db"; then nope "mudi: @service.enabled invented on 4.10"; else ok "mudi: 4.10 service section left alone"; fi
unset GLBB_UBUS_WAN GLBB_DEFAULT_DEV

# ---- 4. check: firmware 4.11 without SQM ---------------------------------

new_env nosqm
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run "$SUT" check
expect_rc "check: no SQM installed exits 4" 4
expect_word "check: says no SQM" "no SQM installed"

# ---- 5. dry-run fix changes nothing --------------------------------------

new_env disabled
before=$(cat "$E/uci.db")
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run "$SUT" --dry-run fix
expect_rc "dry-run fix exits 0" 0
if [ "$before" = "$(cat "$E/uci.db")" ]; then ok "dry-run: uci untouched"; else nope "dry-run: uci was modified"; fi

# ---- 6. fix on a disabled 4.11 box ---------------------------------------

new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
export GLBB_SQM_INIT_LOG="$WORK/init2.log"
run "$SUT" fix --upload 90000
expect_rc "fix: exits 0" 0
[ "$(db_get sqm.@service[0].enabled)" = "1" ] && ok "fix: service section enabled" || nope "fix: service enabled not set"
[ "$(db_get sqm.wan.enabled)" = "1" ] && ok "fix: wan queue enabled" || nope "fix: queue enabled not set"
[ "$(db_get sqm.wan.upload)" = "90000" ] && ok "fix: upload rate written" || nope "fix: upload rate not written ($(db_get sqm.wan.upload))"
[ "$(db_get sqm.wan.qdisc)" = "cake" ] && ok "fix: cake selected" || nope "fix: qdisc not cake"
grep -q 'sqm.wan.enabled=1' "$E/etc/config/sqm" 2>/dev/null && ok "fix: config committed before restart" || nope "fix: config not committed"
grep -q 'sqm restart' "$GLBB_SQM_INIT_LOG" 2>/dev/null && ok "fix: sqm service restarted" || nope "fix: sqm not restarted"
[ "$(cat "$E/tc.state")" = "cake" ] && ok "fix: tc now shows cake" || nope "fix: tc state is $(cat "$E/tc.state")"

run "$SUT" check
expect_rc "fix: check after fix exits 0" 0

# ---- 7. revert ------------------------------------------------------------

run "$SUT" revert
expect_rc "revert: exits 0" 0
grep -q 'sqm.wan.enabled=0' "$E/etc/config/sqm" && ok "revert: config restored" || nope "revert: config not restored"

# ---- 8. fix on 4.8 installs sqm-scripts first ----------------------------

new_env 48
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state" GLBB_PKG_LOG="$WORK/pkg48.log"
run "$SUT" fix --upload 90000
expect_rc "4.8 fix: exits 0" 0
grep -q 'opkg install sqm-scripts' "$GLBB_PKG_LOG" 2>/dev/null && ok "4.8 fix: installed sqm-scripts via opkg" || nope "4.8 fix: opkg install not called"
[ "$(db_get sqm.wan.upload)" = "90000" ] && ok "4.8 fix: rate written" || nope "4.8 fix: no queue written"

# ---- 8b. fix refuses on a LAN bridge (mesh node) --------------------------

new_env 48
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state" GLBB_PKG_LOG="$WORK/pkgnode.log"
export GLBB_UBUS_WAN=none GLBB_DEFAULT_DEV=br-lan
run "$SUT" fix --upload 90000
expect_rc "node: fix refuses a br-lan WAN with exit 2" 2
expect_word "node: explains it looks like a mesh node" "mesh node"
if [ -s "$GLBB_PKG_LOG" ]; then nope "node: package manager was already called"; else ok "node: nothing installed before the refusal"; fi
unset GLBB_UBUS_WAN GLBB_DEFAULT_DEV

# ---- 9. test: latency under load -----------------------------------------

new_env enabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
export GLBB_LOAD_MARK="$WORK/loadmark"
rm -f "$GLBB_LOAD_MARK"
run "$SUT" test --seconds 6 --streams 2
expect_rc "test: exits 0 (mild is not a failure)" 0
expect_word "test: reports idle latency" "idle:   4.5"
expect_word "test: reports loaded latency" "loaded: 12.5"
expect_word "test: computes the delta" "+8.0"

# ---- 9b. wizard: explains each step, previews, applies on confirm ---------

new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state" GLBB_SQM_INIT_LOG="$WORK/initwiz.log"
run_pipe 'n\n1\n90\nn\ny\n' "$SUT" wizard
expect_rc "wizard: exits 0" 0
expect_word "wizard: narrates step 1" "[Step 1/7]"
expect_word "wizard: explains what it sees in plain words" "In short: the protection is off"
expect_word "wizard: says smart queue is installed but off" "installed but switched OFF"
expect_word "wizard: narrates step 5 rates" "[Step 5/7] How fast is your internet?"
expect_word "wizard: says what will change" "here is exactly what will change"
expect_word "wizard: shows the dry-run preview" "Dry run: nothing was changed"
expect_word "wizard: shows the technical preview heading" "Technical preview (nothing has been changed yet):"
expect_word "wizard: narrates step 7 verify" "[Step 7/7] Checking the result"
[ "$(db_get sqm.wan.enabled)" = "1" ] && ok "wizard: applied after the confirmation" || nope "wizard: not applied"
[ "$(db_get sqm.wan.upload)" = "90000" ] && ok "wizard: 90 read as 90 Mbit/s = 90000 kbit" || nope "wizard: upload is $(db_get sqm.wan.upload)"
[ "$(db_get sqm.wan.qdisc)" = "cake" ] && ok "wizard: chose cake" || nope "wizard: qdisc is $(db_get sqm.wan.qdisc)"

# 90M is understood the same way
new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run_pipe 'n\n1\n90M\nn\ny\n' "$SUT" wizard
[ "$(db_get sqm.wan.upload)" = "90000" ] && ok "wizard: '90M' also read as Mbit/s" || nope "wizard: 90M gave $(db_get sqm.wan.upload)"

# a bad answer is re-asked, not fatal
new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
run_pipe 'n\n1\nfast\n50\nn\ny\n' "$SUT" wizard
expect_rc "wizard: re-asks after a bad answer" 0
expect_word "wizard: explains the bad answer" "did not understand 'fast'"
[ "$(db_get sqm.wan.upload)" = "50000" ] && ok "wizard: used the corrected answer" || nope "wizard: upload is $(db_get sqm.wan.upload)"

# declining leaves the config untouched
new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
before=$(cat "$E/uci.db")
run_pipe 'n\n1\n90\nn\nn\n' "$SUT" wizard
expect_rc "wizard: declining exits 0" 0
expect_word "wizard: confirm prompt shown" "Apply these changes now? [Y/n]:"
if [ "$before" = "$(cat "$E/uci.db")" ]; then ok "wizard: declined run left uci untouched"; else nope "wizard: declined run modified uci"; fi

# option 3 stops without changes
new_env disabled
export GLBB_UCI_DB="$E/uci.db" GLBB_TC_STATE="$E/tc.state"
before=$(cat "$E/uci.db")
run_pipe 'n\n3\n' "$SUT" wizard
expect_rc "wizard: stop option exits 0" 0
expect_word "wizard: stop says nothing changed" "Nothing was changed"
if [ "$before" = "$(cat "$E/uci.db")" ]; then ok "wizard: stop option left uci untouched"; else nope "wizard: stop option modified uci"; fi

# ---- 10. usage ------------------------------------------------------------

run "$SUT" nonsense
expect_rc "unknown command exits 2" 2

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
