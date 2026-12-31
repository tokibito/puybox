#!/usr/bin/env bash
# Tests install.sh with a made-up release on disk. Needs neither the network, root nor a build
set -euo pipefail
cd "$(dirname "$0")/.."
script=$PWD/install.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export PUYBOX_RELEASES_URL="file://$work/releases"
export PUYBOX_INSTALL_DIR="$work/my bin"
unset PUYBOX_VERSION PUYBOX_SILENT

fail() {
  echo "FAILED: $1" >&2
  cat "$work/log" >&2
  exit 1
}

# release <folder> <version>
release() {
  local out="$work/releases/$1" target
  mkdir -p "$out"
  for target in linux-x64 linux-arm64; do
    mkdir -p "$work/puybox-$target"
    printf '#!/bin/sh\necho "%s %s"\nexit 2\n' "$target" "$2" > "$work/puybox-$target/puybox"
    tar -czf "$out/puybox-$target.tar.gz" -C "$work" "puybox-$target"
  done
  (cd "$out" && sha256sum puybox-* > SHA256SUMS)
}

# A uname for other computers
mkdir "$work/fake"
# shellcheck disable=SC2016  # the variables are for the made-up program
printf '#!/bin/sh\nif [ "$1" = -s ]; then echo "$FAKE_OS"; else echo "$FAKE_ARCH"; fi\n' > "$work/fake/uname"
chmod +x "$work/fake/uname"
computer() { FAKE_OS=$1 FAKE_ARCH=$2 PATH="$work/fake:$PATH" install; }

# Through a pipe, as users run it
install() { sh < "$script" > "$work/log" 2>&1; }
installed() { [ "$("$PUYBOX_INSTALL_DIR/puybox")" = "$1" ]; }

release latest/download 2.0.0
release download/v1.0.0 1.0.0

PUYBOX_VERSION=1.0.0 computer Linux x86_64 || fail 'install a version'
installed 'linux-x64 1.0.0' || fail 'the version asked for is installed'
grep -q 'is not in PATH' "$work/log" || fail 'say that the folder is not in PATH'
PATH="$PUYBOX_INSTALL_DIR:$PATH" computer Linux x86_64 || fail 'update to the latest'
installed 'linux-x64 2.0.0' || fail 'the latest version is installed'
if grep -q 'not in PATH' "$work/log"; then fail 'say nothing of PATH when it is right'; fi
computer Linux aarch64 || fail 'install for arm64'
installed 'linux-arm64 2.0.0' || fail 'the program for arm64 is installed'
PUYBOX_SILENT=1 PATH="$PUYBOX_INSTALL_DIR:$PATH" computer Linux aarch64 || fail 'install silently'
[ ! -s "$work/log" ] || fail 'print nothing when silent'

if computer Linux riscv64; then fail 'refuse another processor'; fi
if computer FreeBSD x86_64; then fail 'refuse another system'; fi
if PUYBOX_INSTALL_DIR=/proc/puybox computer Linux x86_64; then fail 'refuse a folder it cannot write to'; fi
grep -q 'sudo sh' "$work/log" || fail 'tell to use sudo'

mkdir "$work/mac"
(cd "$work/mac" && unset PUYBOX_INSTALL_DIR && computer Darwin arm64) || fail 'get the program on macOS'
[ "$("$work/mac/puybox")" = 'linux-arm64 2.0.0' ] || fail 'it is in the current folder'
grep -q 'does not run on this computer' "$work/log" || fail 'say that it is for Linux'

release latest/download 3.0.0
for archive in "$work"/releases/latest/download/*.tar.gz; do echo broken >> "$archive"; done
if computer Linux aarch64; then fail 'refuse a wrong hash'; fi
grep -q 'nothing was installed' "$work/log" || fail 'say that the hash is wrong'
if PUYBOX_VERSION=9.9.9 computer Linux aarch64; then fail 'refuse a version that does not exist'; fi
installed 'linux-arm64 2.0.0' || fail 'keep the old version after a failure'

echo 'install.sh: all passed'
