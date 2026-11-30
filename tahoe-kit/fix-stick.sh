#!/bin/bash
# Fix the OpenCore on an already-built Tahoe stick so its picker lists Apple's recovery — without rebuilding it.
#
#   sudo ./fix-stick.sh /dev/sdX            the whole stick (the script finds its OPENCORE partition)
#
# A stick made before osxLOQ Setup 2.0.1 / this kit copied your EFI's config as it was. If that config hides auxiliary
# entries (HideAuxiliary), scans too little (ScanPolicy) or has no HFS+ driver, OpenCore boots but shows no macOS
# entry. This applies usb_config.py to the stick's OPENCORE partition (fetching OpenHfsPlus.efi from the official
# OpenCore release if the stick has no HFS+ driver), checks the recovery files are there, and leaves TAHOE (the
# 17 GB installer) alone. Your laptop's own EFI is not touched.
set -euo pipefail
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH
HERE=$(cd "$(dirname "$0")" && pwd)
DEV=${1:-}
die() { echo "✗ $*" >&2; exit 1; }
ci() { find "$1" -maxdepth 1 -iname "$2" -print -quit 2>/dev/null; }
[ -n "$DEV" ] || { sed -n 2,11p "$0"; exit 2; }
. "$HERE/deps.sh"; need_tools python3 curl lsblk || die "the tools above are needed"
if [ -d "$DEV" ]; then                                  # a mounted OPENCORE partition (or a test folder): no root needed
    MP=$DEV; P1="$DEV"; [ -w "$MP" ] || die "$MP is not writable (run with sudo)"
else
    [ "$(id -u)" = 0 ] || die "run with sudo"
    [ -b "$DEV" ] || die "$DEV is not a block device"
    P1=$(lsblk -nlpo NAME,LABEL "$DEV" | awk '$2 == "OPENCORE" {print $1; exit}')
    [ -n "$P1" ] || die "$DEV has no partition labelled OPENCORE: is it a stick made by osxLOQ Setup / make-tahoe-usb.sh?"
    MP=$(findmnt -nro TARGET "$P1" | head -1 || true)
    if [ -z "$MP" ]; then MP=$(mktemp -d); mount "$P1" "$MP"; trap 'sync; umount "$MP"; rmdir "$MP"' EXIT; fi
fi
OC=$(ci "$MP/EFI" OC); [ -n "$OC" ] && [ -n "$(ci "$OC" config.plist)" ] || die "no EFI/OC/config.plist on $P1"
R="$MP/com.apple.recovery.boot"
ls "$R"/*.dmg >/dev/null 2>&1 && ls "$R"/*.chunklist >/dev/null 2>&1 \
    || die "no recovery image in $R: the stick's recovery download did not finish; build the stick again"
echo "✓ recovery image: $(cd "$R" && ls *.dmg | tr '\n' ' ')($(du -sh "$R" | cut -f1))"
if [ "$(cat "$R/.contentDetails" 2>/dev/null)" != "macOS Tahoe Recovery" ]; then
    printf 'macOS Tahoe Recovery' > "$R/.contentDetails"
    echo "  picker entry named \"macOS Tahoe Recovery\" (was \"OPENCORE (dmg)\")"
fi
hfs=()
drv=$(ci "$OC" Drivers)
if ! { [ -n "$drv" ] && { [ -n "$(ci "$drv" OpenHfsPlus.efi)" ] || [ -n "$(ci "$drv" HfsPlus.efi)" ]; }; }; then
    W=$(mktemp -d)
    echo "== no HFS+ driver on the stick: fetching OpenHfsPlus.efi from the official OpenCore release"
    tag=$(bash "$HERE/oc-release.sh" "$W" OC/Drivers/OpenHfsPlus.efi) || die "could not get OpenHfsPlus.efi"
    echo "   OpenCore $tag"; hfs=(--hfs "$W/OpenHfsPlus.efi")
fi
CFG=$(ci "$OC" config.plist)
[ -e "$CFG.before-fix" ] || cp "$CFG" "$CFG.before-fix"         # the stick's original, kept from the first fix
echo "== the stick's config.plist (original kept as config.plist.before-fix)"
python3 "$HERE/usb_config.py" "$OC" "${hfs[@]}" || die "still no HFS+ driver on the stick"
sync
echo "✓ Done. Boot from the stick again and choose \"macOS Tahoe Recovery\" in the picker (no Space needed)."
echo "  Still nothing? Press Space in the picker, and check the BIOS boots the stick in UEFI mode."
