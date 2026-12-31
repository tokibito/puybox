#!/bin/sh
# Installs puybox from the releases on GitHub, on Linux (x86_64 and arm64):
#
#     curl -fsSL https://raw.githubusercontent.com/tokibito/puybox/main/install.sh | sudo sh
#
# On macOS, where containers of Linux cannot run, it puts the program for a Linux VM into the current
# folder. There it needs no sudo.
#
# Environment variables, which belong after `sudo`, as in `sudo PUYBOX_VERSION=0.3.0 sh`:
#   PUYBOX_VERSION       the version to install, such as `0.3.0`; the latest by default. Those before
#                        0.3.0 cannot be installed this way
#   PUYBOX_INSTALL_DIR   where to put the program; `/usr/local/bin` by default, as sudo finds it there
#   PUYBOX_SILENT        `1` shows only errors
#   PUYBOX_RELEASES_URL  where to download from instead of GitHub, for tests
#
# Run it again to update. It changes no settings and installs no packages.

set -eu

say() {
    [ "${PUYBOX_SILENT:-}" = 1 ] || printf 'puybox-install: %s\n' "$1"
}

fail() {
    printf 'puybox-install: error: %s\n' "$1" >&2
    exit 1
}

detect_target() {
    arch=$(uname -m)
    # A shell under Rosetta reports x86_64 on Apple Silicon
    if [ "$os" = Darwin ] && [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ]; then
        arch=arm64
    fi
    case "$os" in
        Linux | Darwin) ;;
        *) fail "this script does not support $os; on Windows, use install.ps1" ;;
    esac
    case "$arch" in
        x86_64 | amd64) echo linux-x64 ;;
        aarch64 | arm64) echo linux-arm64 ;;
        *) fail "there is no release for $arch" ;;
    esac
}

fetch() {
    curl -fsSL --retry 3 -o "$2" "$1" || fail "cannot download $1"
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        shasum -a 256 "$1"
    fi | cut -d ' ' -f 1
}

# In a function, so that a download of this script that is cut off runs nothing
main() {
    os=$(uname -s)
    target=$(detect_target)
    command -v curl >/dev/null 2>&1 || fail "curl is needed; install it and try again"
    url=${PUYBOX_RELEASES_URL:-https://github.com/tokibito/puybox/releases}
    if [ -n "${PUYBOX_VERSION:-}" ]; then
        url=$url/download/v${PUYBOX_VERSION#v}
    else
        url=$url/latest/download
    fi
    default=/usr/local/bin
    [ "$os" = Linux ] || default=.
    bin=${PUYBOX_INSTALL_DIR:-$default}
    name=puybox-$target
    archive=$name.tar.gz

    # Before the download
    { mkdir -p "$bin" && [ -w "$bin" ]; } 2>/dev/null ||
        fail "cannot write to $bin; run this with sudo (\`curl ... | sudo sh\`), or set PUYBOX_INSTALL_DIR"
    bin=$(cd "$bin" && pwd)

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' INT TERM

    say "downloading $url/$archive"
    fetch "$url/SHA256SUMS" "$tmp/SHA256SUMS"
    fetch "$url/$archive" "$tmp/$archive"
    want=$(awk -v name="$archive" '$2 == name { print $1 }' "$tmp/SHA256SUMS")
    [ -n "$want" ] || fail "SHA256SUMS of the release does not list $archive"
    got=$(sha256 "$tmp/$archive")
    [ "$got" = "$want" ] || fail "the SHA-256 of $archive is '$got' instead of '$want'; nothing was installed, try again"
    tar -xzf "$tmp/$archive" -C "$tmp" || fail "cannot unpack $archive"

    # A running program cannot be overwritten, but it can be replaced
    cp "$tmp/$name/puybox" "$bin/.puybox.new" || fail "cannot write to $bin"
    chmod 755 "$bin/.puybox.new"
    mv -f "$bin/.puybox.new" "$bin/puybox" || fail "cannot write to $bin"

    if [ "$os" != Linux ]; then
        say "put puybox for Linux at $bin/puybox; it does not run on this computer. In a Linux VM, install it with:"
        say "    sudo install puybox /usr/local/bin/puybox"
        return
    fi
    # Without arguments it shows its usage, which counts as an error
    code=0
    "$bin/puybox" >/dev/null 2>&1 || code=$?
    [ "$code" = 2 ] || fail "installed $bin/puybox, but it does not run on this computer"
    say "installed $bin/puybox"
    case ":$PATH:" in
        *":$bin:"*) ;;
        *) say "$bin is not in PATH" ;;
    esac
    # Some users have no sbin in PATH, but root has
    missing=
    for command in ip nft; do
        PATH="$PATH:/usr/sbin:/sbin" command -v "$command" >/dev/null 2>&1 || missing="$missing $command"
    done
    [ -z "$missing" ] ||
        say "puybox also needs:$missing. On Debian and Ubuntu: sudo apt-get install iproute2 nftables"
}

main
