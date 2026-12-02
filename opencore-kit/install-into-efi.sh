#!/bin/bash
# Put this kit's kexts, your compiled SSDTs and the AMD patches into your OpenCore EFI — on Arch Linux.
#
#   sudo ./acpi/build-acpi.sh                 # 1. compile SSDTs from THIS laptop (writes acpi/out/)
#   sudo ./install-into-efi.sh [EFI] [--dry-run] [--cores N] [--intel-wifi yes|no] [--realtek-wifi auto|yes|no] [--no-nullarc]
#                              [--no-partmgr] [--tahoe-fixes]
#
# Also puts the Partition Manager (PartMgr.efi, github.com/Howarddj/opencore-partmgr, fetched pinned by
# partmgr/fetch-partmgr.sh) into EFI/OC/Tools and the OpenCore picker; --no-partmgr switches it off.
# --tahoe-fixes: what macOS Tahoe needs to boot from this EFI after installing (tahoe_fixes.py): a Mac model it accepts,
# with new serials from macserial only when the model or the serials need it, the memory quirks this laptop needs, CPU,
# HPET, APFS and NVRAM settings. --dry-run lists them first.
#
# --realtek-wifi (default auto: on when lspci shows an rtw89 card such as the RTL8852BE, 10ec:b852): downloads the
# pinned AirPort_RTW89 0.7.1 + Ventura Wi-Fi stack (wifi/fetch-realtek-wifi.sh) and wires them in.
#
# EFI defaults to the ESP found by bootctl, else /efi, /boot or /boot/efi (whichever has EFI/OC).
# A complete backup of the EFI folder is written to ~/EFI-backup-<date>.tar.gz before anything changes.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "✗ run with sudo"; exit 1; }
. "$HERE/deps.sh"; need_tools python3 lspci || exit 1      # any distro: pacman, apt, dnf or zypper

EFI=""; ARGS=()
for x in "$@"; do case "$x" in --*|[0-9]*|yes|no|auto) ARGS+=("$x") ;; *) [ -z "$EFI" ] && EFI=$x || ARGS+=("$x") ;; esac; done
ci() { find "$1" -maxdepth 1 -iname "$2" -print -quit 2>/dev/null; }
if [ -z "$EFI" ]; then
    for esp in "$(bootctl --print-esp-path 2>/dev/null || true)" /efi /boot /boot/efi; do
        [ -n "$esp" ] && e=$(ci "$esp" EFI) && [ -n "$e" ] && [ -n "$(ci "$e" OC)" ] && { EFI=$e; break; }
    done
fi
[ -n "$EFI" ] && [ -d "$EFI" ] || { echo "✗ no EFI folder with OC/ found — pass it as the first argument"; exit 1; }
OC=$(ci "$EFI" OC); [ "$(basename "$OC")" = OC ] || { echo "✗ expected $EFI/OC (found $OC)"; exit 1; }
[ -f "$OC/config.plist" ] || { echo "✗ $OC/config.plist not found"; exit 1; }
echo "== EFI: $EFI"

AML=("$HERE"/acpi/out/*.aml)
[ -e "${AML[0]}" ] || { echo "✗ no compiled SSDTs — run: sudo $HERE/acpi/build-acpi.sh"; exit 1; }

DRY=""; RTW=auto; NOPM=""; prev=""
for x in "${ARGS[@]}"; do
    [ "$x" = --dry-run ] && DRY=1
    [ "$x" = --no-partmgr ] && NOPM=1
    [ "$prev" = --realtek-wifi ] && RTW=$x
    case "$x" in --realtek-wifi=*) RTW=${x#*=} ;; esac
    prev=$x
done
case "$RTW" in auto|yes|no) ;; *) echo "✗ --realtek-wifi takes auto, yes or no"; exit 1 ;; esac
if [ "$RTW" = auto ]; then
    # the IDs AirPort_RTW89 0.7.1 matches (update_config.py RTW89_IDS)
    # into a variable first: grep -q in a pipe stops reading early, and under pipefail that reads as "not found"
    NETS=$(lspci -nn 2>/dev/null | grep -i "Network controller" || true)
    if grep -qiE '\[10ec:(b851|8852|a85a|b852|b85b|b520|c852|8922|892b|892d|882d|895d)\]' <<<"$NETS"; then
        RTW=yes; echo "== Realtek Wi-Fi card found:$(grep -i '10ec:' <<<"$NETS" | head -1 | cut -d: -f3-)"
    else RTW=no; fi
fi
WIFI_KEXTS=()
if [ "$RTW" = yes ]; then
    bash "$HERE/wifi/fetch-realtek-wifi.sh"
    WIFI_KEXTS=("$HERE"/wifi/kexts/*.kext)
fi
# the Partition Manager comes from its own repo's release (partmgr/fetch-partmgr.sh, pinned; bundled in osxLOQ Setup)
if [ -z "$NOPM" ] && ! bash "$HERE/partmgr/fetch-partmgr.sh"; then
    echo "! PartMgr.efi could not be downloaded: carrying on without it (an existing copy in OC/Tools stays)"; NOPM=1
fi
if [ -z "$DRY" ]; then
    U=${SUDO_USER:-root}; H=$(getent passwd "$U" | cut -d: -f6)
    BK="$H/EFI-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    tar -czf "$BK" -C "$(dirname "$EFI")" "$(basename "$EFI")" && chown "$U": "$BK"
    echo "✓ backup: $BK   (restore: sudo tar -xzf $BK -C $(dirname "$EFI"))"

    mkdir -p "$OC/Kexts" "$OC/ACPI"
    for k in "$HERE"/EFI-additions/OC/Kexts/*.kext; do
        rm -rf "$OC/Kexts/$(basename "$k")"; cp -r "$k" "$OC/Kexts/"
    done
    echo "✓ copied $(ls -d "$HERE"/EFI-additions/OC/Kexts/*.kext | wc -l) kexts"
    for k in "${WIFI_KEXTS[@]}"; do rm -rf "$OC/Kexts/$(basename "$k")"; cp -r "$k" "$OC/Kexts/"; done
    [ ${#WIFI_KEXTS[@]} = 0 ] || echo "✓ copied the Realtek Wi-Fi kexts: $(for k in "${WIFI_KEXTS[@]}"; do basename "$k"; done | tr '\n' ' ')"
    cp "${AML[@]}" "$OC/ACPI/"
    [ -n "$NOPM" ] || { mkdir -p "$OC/Tools"; cp "$HERE/partmgr/PartMgr.efi" "$OC/Tools/"; echo "✓ copied PartMgr.efi (Partition Manager) to OC/Tools"; }
    echo "✓ copied ${#AML[@]} SSDTs: $(cd "$HERE/acpi/out" && ls *.aml | tr '\n' ' ')"
else
    # dry run: work on a temporary copy so the report is accurate but nothing is written
    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    cp -r "$EFI" "$TMP/EFI"; EFI="$TMP/EFI"; OC=$(ci "$EFI" OC)
    mkdir -p "$OC/Kexts" "$OC/ACPI"; cp -r "$HERE"/EFI-additions/OC/Kexts/*.kext "$OC/Kexts/"; cp "${AML[@]}" "$OC/ACPI/"
    for k in "${WIFI_KEXTS[@]}"; do rm -rf "$OC/Kexts/$(basename "$k")"; cp -r "$k" "$OC/Kexts/"; done
    [ -n "$NOPM" ] || { mkdir -p "$OC/Tools"; cp "$HERE/partmgr/PartMgr.efi" "$OC/Tools/"; }
fi

# the resolved choice goes last, so it overrides an "auto" given on the command line
python3 "$HERE/update_config.py" "$EFI" "${ARGS[@]}" --realtek-wifi "$RTW"
