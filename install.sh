#!/bin/sh
# install.sh - install glinet-vlan-qos and its setup wizard
#
# Downloads both scripts and checksums.txt from one ref, verifies the checksums,
# and only then touches /usr/local/sbin. Works with curl, wget or uclient-fetch,
# because stock OpenWrt has no curl at all.
#
#   sh install.sh                 install master
#   sh install.sh --ref v1.1.0    install a tagged release
#   sh install.sh --dry-run       resolve and verify, install nothing
#
# GPLv3 - see LICENSE

set -eu

VERSION="1.2.0"
OWNER="wickedyoda"
REPO="glinet-bufferbloat"
REF="${REF:-main}"
INSTALL_DIR="/usr/local/sbin"
FILES="glinet-vlan-qos.sh glinet-vlan-qos-setup.sh"
CHECKSUMS="checksums.txt"
DRY_RUN=0
TMP=""

usage() {
  cat <<EOF
install.sh $VERSION - installer for glinet-vlan-qos

Usage: sh install.sh [options]

  --ref <ref>   git ref to install (branch, tag or commit; default $REF)
  --dry-run     download and verify, write nothing to $INSTALL_DIR
  -h, --help    this text

Installs $FILES into $INSTALL_DIR.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [ -n "$TMP" ] && rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- transport -------------------------------------------------------------
# OpenWrt's busybox may carry wget or uclient-fetch but not curl. Pick what exists
# instead of failing with "curl: not found" halfway through the install.
fetch() {
  url="$1"
  dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$url" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O "$dest" "$url"
  elif command -v uclient-fetch >/dev/null 2>&1; then
    uclient-fetch -q -O "$dest" "$url"
  else
    die "no downloader available - install one of: curl, wget (busybox), uclient-fetch (opkg install uclient-fetch)"
  fi
}

# ---- arguments -------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --ref) [ $# -ge 2 ] || die "--ref needs a value"; REF="$2"; shift 2 ;;
    --ref=*) REF="${1#--ref=}"; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done

# ---- preflight -------------------------------------------------------------
[ "$(id -u)" = "0" ] || die "run as root: the scripts install into $INSTALL_DIR and configure tc"

# URL_BASE exists so the installer can be exercised against a local mirror in
# tests, without inventing a branch on the real remote.
URL="${URL_BASE:-https://raw.githubusercontent.com/${OWNER}/${REPO}/${REF}}"

TMP=$(mktemp -d 2>/dev/null || echo "/tmp/gl-qos-install.$$")
[ -d "$TMP" ] || mkdir -p "$TMP"

printf 'Installing %s at ref %s\n' "$REPO" "$REF"

# one directory, one transport, both files plus the checksum list
for f in $FILES "$CHECKSUMS"; do
  fetch "$URL/$f" "$TMP/$f" || die "could not download $f from $URL (check the ref exists)"
done

# ---- verify before installing ----------------------------------------------
if ! command -v sha256sum >/dev/null 2>&1; then
  die "sha256sum is missing (busybox should provide it) - refusing to install unverified files"
fi
( cd "$TMP" && sha256sum -c "$CHECKSUMS" ) || die "checksum verification failed - nothing was installed"

if [ "$DRY_RUN" = "1" ]; then
  printf 'dry run: verified %s; %s not touched\n' "$FILES" "$INSTALL_DIR"
  exit 0
fi

# ---- install ---------------------------------------------------------------
mkdir -p "$INSTALL_DIR"
for f in $FILES; do
  cp "$TMP/$f" "$INSTALL_DIR/$f"
  chmod 0755 "$INSTALL_DIR/$f"
done

printf 'Installed and verified:\n'
for f in $FILES; do
  printf '  %s\n' "$INSTALL_DIR/$f"
done
printf 'Run %s/glinet-vlan-qos-setup.sh to configure QoS\n' "$INSTALL_DIR"
