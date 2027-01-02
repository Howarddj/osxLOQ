#!/bin/bash
# Check a built Tahoe stick against this osxLOQ build, and update what is out of date — without erasing anything.
#
#   stick-update.sh check  DEV|FOLDER [--postinstall FILE] [--json]
#   sudo stick-update.sh update DEV|FOLDER [--postinstall FILE]
#
#   DEV      the whole stick (/dev/sdX): its partitions labelled OPENCORE and TAHOE are found and mounted (an
#            already mounted one is used where it is). Needs root unless both are mounted already.
#   FOLDER   the mounted OPENCORE partition (it holds EFI/OC); add --tahoe FOLDER for the mounted TAHOE partition.
#
# Compares the stick's kexts, Realtek Wi-Fi kexts, Partition Manager, OpenCore settings for a stick and the osxLOQ
# post-install folder with the files of this build (stick_update.py says how); `update` replaces what is older, after
# saving it in EFI/osxloq-update-backup-*.tar.gz on the stick. The installer (TAHOE) and your laptop's EFI are not touched.
# The Wi-Fi kexts and the Partition Manager are the pinned, SHA-256 checked ones the build downloads on demand
# (opencore-kit/wifi/fetch-realtek-wifi.sh, partmgr/fetch-partmgr.sh): fetched here only if the stick uses them.
# --postinstall FILE: the build's osxLOQ-postinstall.tar.gz (get-postinstall.sh fetches it) to compare and put on the stick.
# --kit DIR: the opencore kit (default: ../opencore in the app's kit folder, else ../opencore-kit in the repository).
set -euo pipefail
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH
HERE=$(cd "$(dirname "$0")" && pwd)
die() { echo "✗ $*" >&2; exit 1; }
ci() { find "$1" -maxdepth 1 -iname "$2" -print -quit 2>/dev/null; }
MODE=${1:-}; SRC=${2:-}; shift 2 2>/dev/null || true
[ "$MODE" = check ] || [ "$MODE" = update ] || { sed -n 2,17p "$0"; exit 2; }
[ -n "$SRC" ] || { sed -n 2,17p "$0"; exit 2; }
PI=""; TAHOE=""; KIT=""; EXTRA=()
while [ $# -gt 0 ]; do
    case "$1" in --postinstall) PI=${2:-}; shift ;; --tahoe) TAHOE=${2:-}; shift ;; --kit) KIT=${2:-}; shift ;;
                 *) EXTRA+=("$1") ;; esac; shift
done
[ -z "$KIT" ] && for k in "$HERE/../opencore" "$HERE/../opencore-kit"; do [ -d "$k/EFI-additions" ] && { KIT=$(cd "$k" && pwd); break; }; done
[ -d "$KIT/EFI-additions" ] || die "the opencore kit was not found (pass --kit)"
[ -z "$PI" ] || [ -f "$PI" ] || die "--postinstall: $PI not found"
. "$HERE/deps.sh"; need_tools python3 || die "python3 is needed"

MOUNTED=(); TMPS=()
cleanup() { sync; for m in ${MOUNTED[@]+"${MOUNTED[@]}"}; do umount "$m" 2>/dev/null || true; rmdir "$m" 2>/dev/null || true; done
          for t in ${TMPS[@]+"${TMPS[@]}"}; do rm -rf "$t"; done; }
trap cleanup EXIT
is_rw() { findmnt -nro OPTIONS -M "$1" | head -1 | grep -qE '(^|,)rw(,|$)'; }
# mount_part DEV: sets MP_OUT to where DEV is mounted. Not run in a $(...) subshell, so MOUNTED keeps what we mounted.
mount_part() {
    local d=$1 t rwm="" first="" opts="ro"; [ "$MODE" = update ] && opts="rw"
    while IFS= read -r t; do
        [ -n "$t" ] || continue; [ -n "$first" ] || first=$t
        [ -n "$rwm" ] || ! is_rw "$t" || rwm=$t
    done < <(findmnt -nro TARGET -S "$d" 2>/dev/null || true)
    if [ -n "$first" ]; then
        if [ "$MODE" != update ]; then MP_OUT=$first; return; fi
        if [ -n "$rwm" ]; then MP_OUT=$rwm; return; fi
        # only read-only mounts (the desktop's, or a leftover): make the partition writable
        [ "$(id -u)" = 0 ] || die "$d is mounted read-only at $first: run with sudo"
        mount -o remount,rw "$d" 2>/dev/null || true
        while IFS= read -r t; do [ -n "$t" ] || continue; ! is_rw "$t" || { MP_OUT=$t; return; }; done < <(findmnt -nro TARGET -S "$d" 2>/dev/null || true)
        echo "  $d was mounted read-only: unmounting it to mount it writable" >&2
        while IFS= read -r t; do [ -z "$t" ] || umount "$t" 2>/dev/null || die "$d is mounted read-only at $t and could not be unmounted (something is using it)"; done \
            < <(findmnt -nro TARGET -S "$d" 2>/dev/null | tac || true)
    fi
    [ "$(id -u)" = 0 ] || die "$d is not mounted: run with sudo (or mount the stick first)"
    local mp; mp=$(mktemp -d)
    if ! mount -o "$opts" "$d" "$mp" 2>/dev/null; then
        # a stick that was pulled out without unmounting is marked dirty: repair a FAT one, then try again
        if [ "$opts" = rw ] && [ "$(lsblk -ndo FSTYPE "$d")" = vfat ] && command -v fsck.fat >/dev/null; then
            echo "  repairing the FAT file system on $d" >&2; fsck.fat -a "$d" >&2 || true
        fi
        mount -o "$opts" "$d" "$mp" || { rmdir "$mp" 2>/dev/null; die "could not mount $d ($opts)"; }
    fi
    MOUNTED+=("$mp"); MP_OUT=$mp
}
if [ -d "$SRC" ]; then
    MP=$SRC; [ "$MODE" = update ] && { [ -w "$MP" ] || die "$MP is not writable (run with sudo)"; }
else
    [ -b "$SRC" ] || die "$SRC is neither a folder nor a block device"
    P1=$(lsblk -nlpo NAME,LABEL "$SRC" | awk '$2 == "OPENCORE" {print $1; exit}')
    [ -n "$P1" ] || die "$SRC has no partition labelled OPENCORE: is it a stick made by osxLOQ Setup / make-tahoe-usb.sh?"
    mount_part "$P1"; MP=$MP_OUT
    P2=$(lsblk -nlpo NAME,LABEL "$SRC" | awk '$2 == "TAHOE" {print $1; exit}')
    [ -z "$P2" ] || { mount_part "$P2"; TAHOE=$MP_OUT; }
fi
OC=$(ci "$MP/EFI" OC); [ -n "$OC" ] && [ -n "$(ci "$OC" config.plist)" ] || die "no EFI/OC/config.plist on the OPENCORE partition ($MP)"

# what the build carries for the optional parts: fetched (pinned, checked) only if the stick uses them
if [ -d "$OC/Kexts" ] && [ -n "$(ci "$OC/Kexts" AirPort_RTW89.kext)" ] && [ ! -d "$KIT/wifi/kexts/AirPort_RTW89.kext" ]; then
    echo "== the stick has the Realtek Wi-Fi kexts: fetching this build's (pinned, SHA-256 checked)" >&2
    bash "$KIT/wifi/fetch-realtek-wifi.sh" >&2 || echo "! could not fetch the Realtek Wi-Fi kexts: they are not compared" >&2
fi
if [ -d "$OC/Tools" ] && [ -n "$(ci "$OC/Tools" PartMgr.efi)" ] && [ ! -f "$KIT/partmgr/PartMgr.efi" ]; then
    echo "== the stick has the Partition Manager: fetching this build's (pinned, SHA-256 checked)" >&2
    bash "$KIT/partmgr/fetch-partmgr.sh" >&2 || echo "! could not fetch PartMgr.efi: it is not compared" >&2
fi
ARGS=(--oc "$OC" --kit "$KIT"); [ -z "$TAHOE" ] || ARGS+=(--tahoe "$TAHOE"); [ -z "$PI" ] || ARGS+=(--postinstall "$PI")
if [ "$MODE" = update ]; then
    drv=$(ci "$OC" Drivers)
    if ! { [ -n "$drv" ] && { [ -n "$(ci "$drv" OpenHfsPlus.efi)" ] || [ -n "$(ci "$drv" HfsPlus.efi)" ]; }; }; then
        W=$(mktemp -d); TMPS+=("$W")
        echo "== no HFS+ driver on the stick: fetching OpenHfsPlus.efi from the official OpenCore release" >&2
        bash "$HERE/oc-release.sh" "$W" OC/Drivers/OpenHfsPlus.efi >/dev/null || die "could not get OpenHfsPlus.efi"
        ARGS+=(--hfs "$W/OpenHfsPlus.efi")
    fi
fi
python3 "$HERE/stick_update.py" "$MODE" "${ARGS[@]}" ${EXTRA[@]+"${EXTRA[@]}"}
