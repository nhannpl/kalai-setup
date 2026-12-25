#!/usr/bin/env bash
# Kalai guest setup. Run as your own user so the SSH identity belongs to you.
set -euo pipefail
umask 077
fail() { printf 'Kalai: %s\n' "$*" >&2; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }
download() {
    local url="$1" file="$2" expected="$3" actual
    if has curl; then
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 20 "$url" -o "$file"
    else
        wget --https-only -q -O "$file" "$url"
    fi
    if has sha256sum; then actual=$(sha256sum "$file"); else actual=$(shasum -a 256 "$file"); fi
    [ "${actual%% *}" = "$expected" ] || fail "Checksum failed for ${url##*/}. Nothing from this file was run."
}

find_python() {
    local p
    for p in python3 /Library/Frameworks/Python.framework/Versions/3.*/bin/python3 python3.15 python3.14 python3.13 python3.12 python3.11; do
        has "$p" || continue
        # Avoid launching Apple's developer-tools installer from the system stub.
        if [ "$os" = Darwin ] && [ "$(command -v "$p")" = /usr/bin/python3 ] && ! xcode-select -p >/dev/null 2>&1; then continue; fi
        if "$p" -I -c 'import sys,ssl,zipfile; sys.exit(sys.version_info < (3,11))' >/dev/null 2>&1; then
            python=$(command -v "$p")
            return
        fi
    done
    python=''
}

probe() {
    find_python
    missing=()
    if [ -z "$python" ]; then missing+=("Python 3.11+"); fi
    if has ssh && has ssh-keygen; then need_ssh=no; else need_ssh=yes; missing+=("OpenSSH client"); fi
    if has tailscale || { [ "$os" = Darwin ] && [ -d /Applications/Tailscale.app ]; }; then
        need_ts=no
    else
        need_ts=yes
        missing+=("Tailscale")
    fi
}

mac_package() {
    download "$1" "$work/$2.pkg" "$3"
    /usr/sbin/pkgutil --check-signature "$work/$2.pkg" >/dev/null || fail "Invalid package signature for $2."
    sudo /usr/sbin/installer -pkg "$work/$2.pkg" -target /
}

install_mac() {
    if [ -z "$python" ]; then
        mac_package 'https://www.python.org/ftp/python/3.14.11/python-3.14.11-macos11.pkg' python \
            ce89b7aaf6567e80fb08ff2e99626c5779ebf40cba81bcae477060a4b7eefbf9
    fi
    if [ "$need_ssh" = yes ]; then
        has brew || fail "This Mac is missing its built-in OpenSSH client. Restore it or install Homebrew."
        brew install openssh
        export PATH="$(brew --prefix openssh)/bin:$PATH"
    fi
    if [ "$need_ts" = yes ]; then
        mac_package 'https://pkgs.tailscale.com/stable/Tailscale-1.106.7-macos.pkg' tailscale \
            f780fb344d96867fea5ba880237c632748454b100d13ac0fe8785d7fedb6859d
    fi
}

install_linux() {
    local arch sum
    local packages=()
    if has apt-get; then
        if [ -z "$python" ]; then packages+=(python3); fi
        if [ "$need_ssh" = yes ]; then packages+=(openssh-client); fi
        if [ "$need_ts" = yes ]; then
            arch=$(dpkg --print-architecture)
            case "$arch" in
                amd64) sum=b6be8819e3c19ce4eaa9abb0e65a7bf4bd795087232f03499fb1320b09492603 ;;
                arm64) sum=cbf3afe1b26f91d0330efd9df0078893b9914912f7ec93c62a68ad61237f06be ;;
                *) fail "The Debian installer supports amd64 and arm64." ;;
            esac
            download "https://pkgs.tailscale.com/stable/debian/pool/tailscale_1.106.6_${arch}.deb" "$work/tailscale.deb" "$sum"
            packages+=("$work/tailscale.deb")
        fi
        sudo apt-get update
        sudo apt-get install -y --no-remove "${packages[@]}"
    elif has dnf; then
        if [ -z "$python" ]; then packages+=(python3); fi
        if [ "$need_ssh" = yes ]; then packages+=(openssh-clients); fi
        if [ "$need_ts" = yes ]; then packages+=(tailscale); fi
        sudo dnf install -y "${packages[@]}"
    elif has pacman; then
        if [ -z "$python" ]; then packages+=(python); fi
        if [ "$need_ssh" = yes ]; then packages+=(openssh); fi
        if [ "$need_ts" = yes ]; then packages+=(tailscale); fi
        sudo pacman -S --needed --noconfirm "${packages[@]}"
    else
        fail "Use Debian 12+, Ubuntu 24.04+, Fedora or Arch Linux for automated installation."
    fi
    if [ "$need_ts" = yes ]; then sudo systemctl enable --now tailscaled; fi
}

[ "$EUID" -ne 0 ] || fail "Run from a regular user account, without sudo."
os=$(uname -s)
case "$os" in Darwin|Linux) ;; *) fail "Use the Windows setup command in PowerShell." ;; esac
target=${1:-}
[ -n "$target" ] || fail "Use the complete setup command from your host."
work=$(mktemp -d "${TMPDIR:-/tmp}/kalai.XXXXXXXX")
trap 'rm -f -- "$work/kalai.pyz" "$work/python.pkg" "$work/tailscale.pkg" "$work/tailscale.deb"; rmdir "$work"' EXIT
printf 'Downloading and checking Kalai for %s...\n' "$os"
download 'https://nhannpl.github.io/kalai-setup/kalai.pyz?v=94648112dbb2' "$work/kalai.pyz" '94648112dbb2b03f65f8eccbf274a1c4046107b19383bf92d415982f332a7074'
probe
if [ "$target" = --verify ]; then
    printf 'Client verified. Missing prerequisites (%s): %s\n' "${#missing[@]}" "${missing[*]-}"
    if [ -n "$python" ]; then "$python" -I "$work/kalai.pyz" --help; fi
    exit 0
fi
if [ "${#missing[@]}" -gt 0 ]; then
    printf 'Missing software:\n'
    printf '  %s\n' "${missing[@]}"
    if [ "$need_ts" = yes ]; then printf 'Tailscale includes a VPN service. Terms: https://tailscale.com/terms\n'; fi
    read -r -p 'Download and install the items above? [y/N] ' choice
    case "$choice" in [yY]|[yY][eE][sS]) ;; *) fail "Installation cancelled." ;; esac
    if [ "$os" = Darwin ]; then install_mac; else install_linux; fi
    hash -r
    probe
    if [ "${#missing[@]}" -gt 0 ]; then fail "Still missing: ${missing[*]}. Check your OS version."; fi
fi
if [ "$os" = Darwin ] && [ -d /Applications/Tailscale.app ]; then
    printf 'Use the Tailscale menu to sign in. Allow its VPN configuration if prompted.\n'
    /usr/bin/open -a Tailscale
else
    state=$(tailscale status --json 2>/dev/null | "$python" -I -c 'import json,sys;print(json.load(sys.stdin).get("BackendState",""))' 2>/dev/null || true)
    case "$state" in
        NeedsLogin|Stopped)
            read -r -p 'Connect Tailscale now? [Y/n] ' choice
            case "$choice" in n|N|no|No) ;; *) sudo tailscale up ;; esac ;;
        Running) ;;
        *) printf 'Check that Tailscale is running and signed in before entering your seat.\n' ;;
    esac
fi
"$python" -I "$work/kalai.pyz" --target "$target"
