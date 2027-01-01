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
#   PUYBOX_INSTALL_DIR   where to put the program; `/usr/local/bin` by default for root, `~/.local/bin`
#                        for others
#   PUYBOX_ADD_TO_PATH   `1` adds that folder to PATH in the profile of your shell, `0` does not;
#                        asks by default
#   PUYBOX_SILENT        `1` asks nothing, shows only errors, and adds the folder to PATH unless
#                        PUYBOX_ADD_TO_PATH is `0`
#   PUYBOX_RELEASES_URL  where to download from instead of GitHub, for tests
#
# Run it again to update. It installs no packages. puybox has to run as root, and sudo does not look into
# `~/.local/bin`; that is why it is `| sudo sh` above. Where it cannot ask, as in CI, it leaves the profile
# alone unless one of these variables says otherwise.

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

# The file that the user's shell reads in each new terminal
profile() {
    case "${SHELL:-}" in
        */zsh) echo "${ZDOTDIR:-$HOME}/.zshrc" ;;
        */fish) echo "${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/puybox.fish" ;;
        */bash)
            if [ "$(uname -s)" != Darwin ]; then
                echo "$HOME/.bashrc"
                return
            fi
            # Terminals on macOS start login shells, which read only the first of these that exists
            for file in .bash_profile .bash_login .profile; do
                if [ -f "$HOME/$file" ]; then
                    echo "$HOME/$file"
                    return
                fi
            done
            echo "$HOME/.bash_profile"
            ;;
        *) echo "$HOME/.profile" ;;
    esac
}

# Asks on the terminal, as the standard input may be this script. Fails for no, or if nobody can answer
ask() {
    [ -z "${CI:-}" ] || return 1
    (: < /dev/tty) 2>/dev/null || return 1
    printf 'puybox-install: %s [Y/n] ' "$1" > /dev/tty
    read -r answer < /dev/tty || return 1
    case $answer in
        '' | [Yy] | [Yy][Ee][Ss]) ;;
        *) return 1 ;;
    esac
}

# offer_path <folder>: adds it to PATH if the user agrees
offer_path() {
    file=$(profile)
    # shellcheck disable=SC2016  # $PATH is for the shell that reads the profile
    case $file in
        *.fish) line="set -gx PATH '$(printf '%s' "$1" | sed "s/[\\\\']/\\\\&/g")' \$PATH" ;;
        *) line="export PATH=\"$(printf '%s' "$1" | sed 's/[\\"$`]/\\&/g'):\$PATH\"" ;;
    esac
    if grep -qxF "$line" "$file" 2>/dev/null; then
        say "$1 is in PATH in new terminals, from $file. For this one, run:"
        show "$line"
        return
    fi

    add=${PUYBOX_ADD_TO_PATH:-}
    if [ -z "$add" ]; then
        if [ "${PUYBOX_SILENT:-}" = 1 ] || ask "add $1 to your PATH in $file?"; then add=1; fi
    fi
    if [ "$add" != 1 ]; then
        say "$1 is not in PATH; add this line to the profile of your shell, such as $file:"
        show "$line"
        return
    fi
    mkdir -p "$(dirname "$file")" || fail "installed puybox, but cannot write to $file"
    printf '\n# Added by the installer of puybox\n%s\n' "$line" >> "$file" ||
        fail "installed puybox, but cannot write to $file"
    # GitHub Actions starts each step with its own PATH, and takes additions from this file
    if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_PATH"; fi
    # A script cannot change the PATH of the shell that started it
    say "added $1 to PATH in $file, for new terminals. For this one, run:"
    show "$line"
}

show() {
    [ "${PUYBOX_SILENT:-}" = 1 ] || printf '\n    %s\n\n' "$1"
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
    if [ "$os" != Linux ]; then
        bin=${PUYBOX_INSTALL_DIR:-.}
    elif [ "$(id -u)" = 0 ]; then
        bin=${PUYBOX_INSTALL_DIR:-/usr/local/bin}
    else
        bin=${PUYBOX_INSTALL_DIR:-${HOME:?}/.local/bin}
    fi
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
        *) offer_path "$bin" ;;
    esac
    if [ "$(id -u)" != 0 ]; then
        say "puybox has to run as root, and sudo may not look into $bin. Name the whole path:"
        say "    sudo $bin/puybox"
        say "or install it for sudo: curl ... | sudo sh"
    fi
    # Some users have no sbin in PATH, but root has
    missing=
    for command in ip nft; do
        PATH="$PATH:/usr/sbin:/sbin" command -v "$command" >/dev/null 2>&1 || missing="$missing $command"
    done
    [ -z "$missing" ] ||
        say "puybox also needs:$missing. On Debian and Ubuntu: sudo apt-get install iproute2 nftables"
}

main
