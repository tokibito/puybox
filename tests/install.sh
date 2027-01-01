#!/usr/bin/env bash
# Tests install.sh with a made-up release on disk. Needs neither the network, root nor a build
set -euo pipefail
cd "$(dirname "$0")/.."
script=$PWD/install.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export PUYBOX_RELEASES_URL="file://$work/releases"
export PUYBOX_INSTALL_DIR="$work/my bin"
unset PUYBOX_VERSION PUYBOX_SILENT ZDOTDIR XDG_CONFIG_HOME
export PUYBOX_ADD_TO_PATH=0
export HOME="$work/home" SHELL=/bin/zsh GITHUB_PATH="$work/github-path"
mkdir "$HOME"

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

# A uname for other computers, and an id for another user
mkdir "$work/fake"
# shellcheck disable=SC2016  # the variables are for the made-up program
printf '#!/bin/sh\nif [ "$1" = -s ]; then echo "$FAKE_OS"; else echo "$FAKE_ARCH"; fi\n' > "$work/fake/uname"
printf '#!/bin/sh\necho 1000\n' > "$work/fake/id"
chmod +x "$work/fake/uname" "$work/fake/id"
computer() { FAKE_OS=$1 FAKE_ARCH=$2 PATH="$work/fake:$PATH" install; }

# Through a pipe, as users run it
install() { sh < "$script" > "$work/log" 2>&1; }
installed() { [ "$("$PUYBOX_INSTALL_DIR/puybox")" = "$1" ]; }

release latest/download 2.0.0
release download/v1.0.0 1.0.0

PUYBOX_VERSION=1.0.0 computer Linux x86_64 || fail 'install a version'
installed 'linux-x64 1.0.0' || fail 'the version asked for is installed'
grep -qF "export PATH=\"$PUYBOX_INSTALL_DIR:\$PATH\"" "$work/log" || fail 'show how to change PATH'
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

(unset PUYBOX_INSTALL_DIR && computer Linux x86_64) || fail 'install without any setting and without root'
[ -x "$HOME/.local/bin/puybox" ] || fail 'it is in ~/.local/bin'
grep -q 'sudo sh' "$work/log" || fail 'tell how to install it for sudo'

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

# From here on, PATH in the profile
unset PUYBOX_VERSION
release latest/download 2.0.0
rc="$HOME/.zshrc"
line="export PATH=\"$PUYBOX_INSTALL_DIR:\$PATH\""
unset PUYBOX_ADD_TO_PATH
CI=true install || fail 'do not wait for an answer in CI'
[ ! -e "$rc" ] || fail 'leave the profile alone in CI'

PUYBOX_SILENT=1 PUYBOX_ADD_TO_PATH=0 install || fail 'install silently without PATH'
[ ! -e "$rc" ] || fail 'leave the profile alone when told to'
printf 'made up' > "$rc"
PUYBOX_SILENT=1 install || fail 'install silently'
[ ! -s "$work/log" ] || fail 'print nothing when silent'
[ "$(head -n 1 "$rc")" = 'made up' ] || fail 'keep the profile as it is'
[ "$(cat "$GITHUB_PATH")" = "$PUYBOX_INSTALL_DIR" ] || fail 'add the folder for the next steps'
PUYBOX_SILENT=1 install || fail 'install silently again'
[ "$(grep -cxF "$line" "$rc")" = 1 ] || fail 'add the folder only once'

# answer <text>: runs the installer in a terminal of its own, and types the text and Enter
answer() {
  env -u CI python3 - "$1" > "$work/log" 2>&1 <<'PYTHON'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp('sh', ['sh', '-c', 'cat install.sh | sh'])
output, asked = b'', False
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    output += data
    if not asked and b'[Y/n]' in output:
        asked = True
        os.write(fd, sys.argv[1].encode() + b'\n')
print(output.decode())
sys.exit(0 if asked and os.waitpid(pid, 0)[1] == 0 else 1)
PYTHON
}
rm "$rc"
answer n || fail 'ask, and take no for an answer'
[ ! -e "$rc" ] || fail 'leave the profile alone after no'
answer '' || fail 'ask, and take Enter for yes'
grep -qxF "$line" "$rc" || fail 'add the folder after yes'

# Each shell finds the program with what is written for it, whatever is in the name of the folder
export PUYBOX_INSTALL_DIR="$work/it's \$HOME \"\`x\\y"
for shell in bash zsh fish dash; do
  command -v "$shell" > /dev/null || continue
  rm -rf "$HOME"
  mkdir "$HOME"
  SHELL="/bin/$shell" PUYBOX_SILENT=1 install || fail "install for $shell"
  file=$(find "$HOME" -type f)
  # shellcheck disable=SC2016  # $1 is for the shell under test
  if [ "$shell" = fish ]; then
    found=$(fish --no-config -c 'source $argv[1]; puybox' "$file") || true
  else
    found=$("$shell" -c '. "$1"; puybox' "$shell" "$file") || true
  fi
  [[ $found == *' 2.0.0' ]] || fail "$shell finds the program through $file"
done

echo 'install.sh: all passed'
