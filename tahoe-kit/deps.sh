#!/bin/bash
# deps.sh — command-line tools the osxLOQ kits need, installed with this Linux distribution's package manager.
# The same file is in opencore-kit/ and tahoe-kit/ (CI checks they are identical); the osxLOQ Setup app uses it too.
#
#   source deps.sh; need_tools python3 iasl …      install what is missing (asks first on a terminal; DEPS_YES=1 doesn't)
#   bash deps.sh --pm                                the package manager: pacman, apt, dnf or zypper (empty if none)
#   bash deps.sh --distro                            the distribution's name (/etc/os-release PRETTY_NAME)
#   bash deps.sh --missing TOOL…                     "tool package" for each tool not installed
#   bash deps.sh --install TOOL…                     install the packages for the missing tools (as root)
#
# /etc/os-release (ID, ID_LIKE) picks the package manager when several are installed:
#   pacman  Arch, Manjaro, EndeavourOS, CachyOS, Garuda   apt     Debian, Ubuntu, Mint, Pop!_OS, elementary, Zorin
#   dnf     Fedora, RHEL, CentOS, Rocky, Alma, Nobara      zypper  openSUSE Tumbleweed/Leap
# Test hook: DEPS_OS_RELEASE (file used instead of /etc/os-release).

deps_os() { (. "${DEPS_OS_RELEASE:-/etc/os-release}" 2>/dev/null; echo "${ID:-} ${ID_LIKE:-}") }

deps_pm() {
    local want="" pm
    case " $(deps_os) " in
        *" arch "*|*" manjaro "*|*" endeavouros "*|*" cachyos "*|*" garuda "*) want=pacman ;;
        *" debian "*|*" ubuntu "*) want=apt ;;
        *" fedora "*|*" rhel "*|*" centos "*) want=dnf ;;
        *suse*) want=zypper ;;
    esac
    for pm in $want pacman apt dnf zypper; do
        command -v "$([ $pm = apt ] && echo apt-get || echo $pm)" >/dev/null 2>&1 && { echo $pm; return 0; }
    done
    return 0
}

deps_pkg() {   # PM TOOL -> package name
    case "$1:$2" in
        pacman:python3) echo python ;;          *:python3) echo python3 ;;
        pacman:iasl|zypper:iasl) echo acpica ;; *:iasl) echo acpica-tools ;;
        *:lspci) echo pciutils ;;
        pacman:sgdisk|zypper:sgdisk) echo gptfdisk ;; *:sgdisk) echo gdisk ;;
        *:mkfs.vfat) echo dosfstools ;;         *:mkfs.exfat) echo exfatprogs ;;
        *:partprobe) echo parted ;;             *:lsblk|*:findmnt) echo util-linux ;;
        apt:pkexec) echo pkexec ;;              *:pkexec) echo polkit ;;
        *:curl) echo curl ;;                    *:unzip) echo unzip ;;
        *:tar) echo tar ;;                      *:zip) echo zip ;;
        *) echo "$2" ;;
    esac
}

deps_missing() {   # TOOL… -> "tool package" lines
    local pm t; pm=$(deps_pm)
    for t in "$@"; do command -v "$t" >/dev/null 2>&1 || echo "$t $(deps_pkg "${pm:-apt}" "$t")"; done
}

deps_install() {   # TOOL… (as root)
    local pm pkgs; pm=$(deps_pm)
    pkgs=$(deps_missing "$@" | awk '{print $2}' | sort -u | tr '\n' ' ')
    [ -n "${pkgs// /}" ] || return 0
    [ -n "$pm" ] || { echo "✗ no pacman, apt, dnf or zypper here: install $pkgs yourself" >&2; return 1; }
    echo "== installing $pkgs with $pm"
    case $pm in
        pacman) pacman -S --needed --noconfirm $pkgs ;;
        apt)    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y $pkgs ;;
        dnf)    dnf install -y $pkgs ;;
        zypper) zypper --non-interactive install $pkgs ;;
    esac
}

need_tools() {     # install missing tools, asking first on a terminal
    local miss; miss=$(deps_missing "$@")
    [ -n "$miss" ] || return 0
    local pkgs; pkgs=$(awk '{print $2}' <<<"$miss" | sort -u | tr '\n' ' ')
    if [ -z "${DEPS_YES:-}" ]; then
        if [ -t 0 ]; then
            read -r -p "Missing: $(awk '{print $1}' <<<"$miss" | tr '\n' ' ')— install $pkgs with $(deps_pm)? [Y/n] " a
            case "$a" in [Nn]*) echo "✗ cancelled" >&2; return 1 ;; esac
        else
            echo "✗ missing: $(awk '{print $1}' <<<"$miss" | tr '\n' ' ')— install $pkgs ($(deps_pm)) and run again" >&2; return 1
        fi
    fi
    [ "$(id -u)" = 0 ] || { echo "✗ installing $pkgs needs root" >&2; return 1; }
    deps_install "$@"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "${1:-}" in
        --pm) deps_pm ;;
        --distro) (. "${DEPS_OS_RELEASE:-/etc/os-release}" 2>/dev/null; echo "${PRETTY_NAME:-${NAME:-Linux}}") ;;
        --missing) shift; deps_missing "$@" ;;
        --install) shift; deps_install "$@" ;;
        *) sed -n 2,16p "$0"; exit 2 ;;
    esac
fi
