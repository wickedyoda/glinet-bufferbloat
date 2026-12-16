#!/bin/sh
# tests/smoke.sh - everything that can be checked without a router.
#
# Run it from anywhere: sh tests/smoke.sh
# It uses bash/dash for syntax and, when docker is available, runs the scripts
# inside openwrt/rootfs so busybox ash - the shell that actually runs them - is
# the one under test.

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=${IMAGE:-openwrt/rootfs:x86-64}
FAILED=0
PORT=${PORT:-8971}
MIRROR_PID=""

ok() { printf 'ok   %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAILED=1; }
note() { printf 'note %s\n' "$*"; }

cleanup() {
  [ -n "$MIRROR_PID" ] && kill "$MIRROR_PID" 2>/dev/null && wait "$MIRROR_PID" 2>/dev/null
  return 0
}
trap cleanup EXIT INT TERM

printf 'repo: %s\n\n' "$ROOT"

# --- 1. syntax ------------------------------------------------------------
for f in "$ROOT"/*.sh "$ROOT"/tests/*.sh; do
  [ -f "$f" ] || continue
  if sh -n "$f" 2>/dev/null; then ok "syntax $(basename "$f")"; else fail "syntax $(basename "$f")"; fi
done

# --- 2. shellcheck --------------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  if ( cd "$ROOT" && shellcheck -s sh --severity=warning ./*.sh ./tests/smoke.sh ); then
    ok "shellcheck (warning and above)"
  else
    fail "shellcheck (warning and above)"
  fi
else
  note "shellcheck not installed - skipped"
fi

# --- 3. checksum manifest -------------------------------------------------
if ( cd "$ROOT" && sha256sum -c checksums.txt >/dev/null 2>&1 ); then
  ok "checksums.txt matches the scripts"
else
  fail "checksums.txt does not match the scripts (regenerate it)"
fi

listed=$(awk '{print $2}' "$ROOT/checksums.txt" | sort | tr '\n' ' ')
expected="glinet-vlan-qos-setup.sh glinet-vlan-qos.sh "
if [ "$listed" = "$expected" ]; then
  ok "checksums.txt lists exactly the two installable scripts"
else
  fail "checksums.txt lists [$listed], expected [$expected]"
fi

# --- 4. install-costly mistakes ------------------------------------------
if grep -q 'read -p ' "$ROOT"/*.sh 2>/dev/null; then
  fail "a script still uses 'read -p' (busybox accepts the flag and prints nothing)"
else
  ok "no 'read -p' prompts"
fi

if grep -q '_BW_DOWN=' "$ROOT"/*.sh 2>/dev/null; then
  fail "a script still references the retired *_BW_DOWN keys"
else
  ok "no script references *_BW_DOWN"
fi

if grep -q 'USE_U32_FILTERS' "$ROOT"/*.sh 2>/dev/null; then
  fail "dead USE_U32_FILTERS variable is back"
else
  ok "no dead USE_U32_FILTERS variable"
fi

# every script should agree on the version it claims
for f in "$ROOT"/glinet-vlan-qos.sh "$ROOT"/glinet-vlan-qos-setup.sh "$ROOT"/install.sh; do
  grep -q '^VERSION="' "$f" || fail "$(basename "$f") has no VERSION"
done
versions=$(grep -h '^VERSION="' "$ROOT"/*.sh | sort -u | tr -d '" ' | tr '\n' ' ')
[ "$(printf '%s' "$versions" | wc -w)" -eq 1 ] && ok "one version across scripts: $versions" \
  || fail "scripts disagree on the version: $versions"

# --- 5. run it in busybox ash --------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  note "docker not available - skipped the openwrt/rootfs runs"
else
  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    for attempt in 1 2 3; do
      docker pull -q "$IMAGE" >/dev/null 2>&1 && break
      note "pull attempt $attempt for $IMAGE failed; retrying"
      sleep 10
    done
  fi

  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    note "could not obtain $IMAGE - skipped the openwrt/rootfs runs"
  else
    out=$(docker run --rm -v "$ROOT":/s:ro "$IMAGE" sh -c 'sh /s/glinet-vlan-qos.sh version' 2>&1)
    case "$out" in
      "glinet-vlan-qos "* ) ok "engine reports a version in ash ($out)" ;;
      *) fail "engine version in ash: $out" ;;
    esac

    if docker run --rm -v "$ROOT":/s:ro "$IMAGE" sh -c 'sh /s/glinet-vlan-qos.sh --help' >/dev/null 2>&1; then
      ok "--help exits 0"
    else
      fail "--help exits non-zero"
    fi

    if docker run --rm -v "$ROOT":/s:ro "$IMAGE" sh -c 'sh /s/glinet-vlan-qos.sh status' >/dev/null 2>&1; then
      ok "status runs without a router"
    else
      fail "status failed in ash"
    fi

    # the wizard must be usable non-interactively, and must not scale bandwidth by 1000
    conf=$(docker run --rm -e QOS_MODEL=flint3 -e WAN_BW_UP=94000 -e WAN_BW_DOWN=940000 \
      -v "$ROOT":/s:ro "$IMAGE" sh /s/glinet-vlan-qos-setup.sh --dry-run -y 2>&1)
    case "$conf" in
      *_BW_DOWN*) fail "the config still advertises download limits nothing enforces" ;;
      *) ok "no *_BW_DOWN keys are emitted" ;;
    esac
    wrong=""
    for want in "QOS_MODEL=flint3" "WAN_BW_UP=94000"; do
      case "$conf" in *"$want"*) ;; *) wrong="$wrong $want" ;; esac
    done
    if [ -z "$wrong" ]; then ok "--dry-run -y emits the env values unscaled"; else
      fail "--dry-run -y missing:$wrong"
    fi

    # --- fake bridge tree: per-bridge config without a router ------------
    FAKE=$(mktemp -d)
    for br in br-lan br-iot br-guest br-lan-ifb tailscale0; do mkdir -p "$FAKE/$br"; done
    fake=$(docker run --rm -e NET_DIR=/net -e WAN_BW_UP=94000 -e WAN_BW_DOWN=940000 \
      -v "$ROOT":/s:ro -v "$FAKE":/net:ro "$IMAGE" sh /s/glinet-vlan-qos-setup.sh --dry-run -y 2>&1)
    for want in "QOS_LAN_BW_UP=200000" "QOS_IOT_BW_UP=100000" \
                "QOS_GUEST_BW_UP=100000" "QOS_PRIO_LAN=1" "QOS_PRIO_IOT=2" \
                "QOS_PRIO_GUEST=3" "QOS_TAILSCALE_BW_UP=200000"; do
      case "$fake" in *"$want"*) ;; *) fail "fake-net config missing $want" ;; esac
    done
    ok "fake-net config generated for three bridges and tailscale"
    case "$fake" in
      *"IFB"*) fail "the -ifb bridge leaked into the config" ;;
      *"000000"* ) fail "per-bridge bandwidth was multiplied by 1000" ;;
      *) ok "IFB bridge skipped, bandwidth not multiplied" ;;
    esac

    vlans=$(docker run --rm -e NET_DIR=/net -v "$FAKE":/net:ro -v "$ROOT":/s:ro \
      "$IMAGE" sh /s/glinet-vlan-qos.sh detect-vlans 2>&1)
    case "$vlans" in
      *"br-lan (fwmark: 0x10)"*"br-iot (fwmark: 0x20)"*"br-guest (fwmark: 0x30)"*"tailscale0 (fwmark: 0x40)"* )
        ok "detect-vlans lists bridges in the documented order" ;;
      *) fail "detect-vlans output: $(printf '%s' "$vlans" | tr '\n' '|')" ;;
    esac
    case "$vlans" in
      *"ifb"*) fail "detect-vlans shows an IFB device" ;;
      *) ok "detect-vlans hides IFB devices" ;;
    esac
    rm -rf "$FAKE"

    # --- model detection against fake board.json files -------------------
    BOARDS=$(mktemp -d)
    printf '{"model":{"id":"glinet,gl-be9300"}}' > "$BOARDS/flint3.json"
    printf '{"model":{"id":"glinet,gl-mt6000"}}' > "$BOARDS/flint2.json"
    printf '{"model":{"id":"glinet,gl-be3600"}}' > "$BOARDS/slate7.json"
    printf '{"model":{"id":"glinet,gl-be14000"}}' > "$BOARDS/flint4.json"
    printf '{"model":{"id":"glinet,gl-mt3600be"}}' > "$BOARDS/beryl7.json"
    printf '{"model":{"id":"glinet,gl-nosuchmodel"}}' > "$BOARDS/unknown.json"
    model_wrong=""
    for pair in flint3:flint3 flint2:flint2 slate7:slate7 flint4:flint4 beryl7:beryl7 unknown:unknown; do
      file=${pair%%:*}; want=${pair##*:}
      got=$(docker run --rm -e BOARD_FILE="/b/$file.json" -v "$BOARDS":/b:ro -v "$ROOT":/s:ro \
        "$IMAGE" sh -c 'sh /s/glinet-vlan-qos.sh detect' 2>&1 | sed -n 's/^Detected model: //p')
      [ "$got" = "$want" ] || model_wrong="$model_wrong $file->${got:-none}(want $want)"
    done
    if [ -z "$model_wrong" ]; then ok "model detection matches the documented table"; else
      fail "model detection:$model_wrong"
    fi
    rm -rf "$BOARDS"

    # prompts must be visible on busybox (read -p was silently swallowed)
    prompts=$(printf '1\n1\n2\n100000\nn\n' | docker run --rm -i -v "$ROOT":/s:ro \
      "$IMAGE" sh /s/glinet-vlan-qos-setup.sh 2>&1)
    case "$prompts" in
      *"Select mode"*"Select model"*"Select [1-2]"*"WAN upload limit"* ) ok "wizard prompts are printed" ;;
      *) fail "wizard prompts missing on busybox" ;;
    esac

    # --- 6. installer against a local mirror -----------------------------
    if command -v python3 >/dev/null 2>&1; then
      ( cd "$ROOT" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
      MIRROR_PID=$!
      sleep 2
      if docker run --rm --network host -e URL_BASE="http://127.0.0.1:$PORT" -v "$ROOT":/s:ro \
        "$IMAGE" sh -c 'sh /s/install.sh --dry-run' >/dev/null 2>&1; then
        ok "install.sh verifies and refuses to install on --dry-run"
      else
        fail "install.sh --dry-run failed against a local mirror"
      fi

      install=$(docker run --rm --network host -e URL_BASE="http://127.0.0.1:$PORT" -v "$ROOT":/s:ro \
        "$IMAGE" sh -c 'sh /s/install.sh >/dev/null && sh /usr/local/sbin/glinet-vlan-qos.sh version' 2>&1)
      case "$install" in
        "glinet-vlan-qos "*) ok "install.sh installs a runnable engine without curl" ;;
        *) fail "install failed: $install" ;;
      esac
      kill "$MIRROR_PID" 2>/dev/null || true
      wait "$MIRROR_PID" 2>/dev/null || true
      MIRROR_PID=""
    else
      note "python3 not available - skipped the installer mirror test"
    fi
  fi
fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then
  printf 'all checks passed\n'
  exit 0
fi
printf 'some checks failed\n'
exit 1
