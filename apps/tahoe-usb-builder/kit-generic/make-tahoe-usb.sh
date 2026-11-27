#!/bin/bash
# Build a bootable macOS Tahoe 26.6.2 installer USB for an OpenCore hackintosh — on Linux.
#
#   sudo ./make-tahoe-usb.sh /dev/sdX /path/to/your/EFI [version] [--postinstall osxLOQ-postinstall.tar.gz]
#
#   /dev/sdX   the WHOLE USB stick (32 GB or bigger). EVERYTHING ON IT IS ERASED.
#   EFI        your working OpenCore EFI folder (the one that contains OC/ and BOOT/),
#              e.g. /boot/efi/EFI if OpenCore lives on this laptop's ESP, or a backup copy.
#   version    default 26.6.2 (what nullarc is tested on). "26.6" = newest 26.6.x.
#
# The stick ends up with two partitions:
#   1. OPENCORE (FAT32, 2 GB): a copy of your EFI + Apple's Tahoe recovery image (com.apple.recovery.boot)
#   2. TAHOE    (exFAT, rest): Apple's full InstallAssistant.pkg for the pinned version (~17 GB)
# Recovery on its own always installs the NEWEST Tahoe (26.7.x); the full package on partition 2 is
# what lets you install exactly 26.6.2. Everything is downloaded from Apple; nothing is modified.
#
# Needs: python3, sgdisk (gdisk), mkfs.vfat (dosfstools), mkfs.exfat (exfatprogs), curl, lsblk.
set -euo pipefail
# --postinstall FILE (or OSXLOQ_POSTINSTALL=FILE): the osxLOQ post-install bundle (CI artifact osxLOQ-postinstall-<commit>;
# get-postinstall.sh fetches it). Its osxLOQ folder goes on the TAHOE partition: the "osxLOQ Post-Install" app, run in
# the stick's recovery after the install and before the first boot, stages the GPU drivers and sets up Realtek Wi-Fi.
PI=${OSXLOQ_POSTINSTALL:-}; _a=()
while [ $# -gt 0 ]; do
    case "$1" in --postinstall) PI=${2:-}; shift ;; --postinstall=*) PI=${1#*=} ;; *) _a+=("$1") ;; esac; shift
done
set -- ${_a[@]+"${_a[@]}"}
# Use the system's own libraries and Python: a terminal started from Steam, umu/Proton or a Flatpak
# leaves these pointing at older bundled copies, which breaks python3 (pyexpat/plistlib) and others.
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH

DEV=${1:-}; EFI=${2:-}; VER=${3:-26.6.2}
HERE=$(cd "$(dirname "$0")" && pwd)
BOARD=Mac-CFF7D910A743CAAF          # OpenCorePkg recovery_urls.txt: Tahoe
MACREC_URL=https://raw.githubusercontent.com/acidanthera/OpenCorePkg/master/Utilities/macrecovery/macrecovery.py

die() { echo "✗ $*" >&2; exit 1; }
[ -n "$DEV" ] && [ -n "$EFI" ] || { sed -n '2,20p' "$0"; exit 1; }
[ "$(id -u)" = 0 ] || die "run with sudo"
if [ -n "$PI" ]; then
    [ -f "$PI" ] || die "--postinstall: $PI not found"
    pil=$(tar -tzf "$PI" 2>/dev/null) || die "--postinstall: $PI is not a .tar.gz"
    for f in osxLOQ/postinstall.sh osxLOQ/payload.tar.gz osxLOQ/wifi-kexts.tar.gz osxLOQ/SHA256SUMS \
             "osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install" osxLOQ/firstboot/firstboot.sh; do
        grep -qxF "$f" <<<"$pil" || die "--postinstall: $PI has no $f (use the osxLOQ-postinstall.tar.gz from the osxLOQ build)"
    done
    echo "✓ osxLOQ post-install bundle: $PI ($(du -h "$PI" | cut -f1))"
fi
for t in python3 sgdisk mkfs.vfat mkfs.exfat curl lsblk partprobe; do
    command -v $t >/dev/null || die "$t is missing — e.g. sudo apt install gdisk dosfstools exfatprogs curl parted"
done

# --- check the EFI folder -----------------------------------------------------------
[ -f "$EFI/OC/OpenCore.efi" ] || die "$EFI/OC/OpenCore.efi not found — give the EFI folder that contains OC/"
[ -f "$EFI/OC/config.plist" ] || die "$EFI/OC/config.plist not found"
[ -f "$EFI/BOOT/BOOTx64.efi" ] || die "$EFI/BOOT/BOOTx64.efi not found — copy OpenCore's EFI/BOOT/BOOTx64.efi from the OpenCore release you use"
if [ -z "${FORCE_BOOT:-}" ] && grep -aqE 'GNU GRUB|UEFI SHIM|grub_' "$EFI/BOOT/BOOTx64.efi"; then  # FORCE_BOOT=1 skips this check
    die "$EFI/BOOT/BOOTx64.efi is GRUB/shim, not OpenCore. Copy EFI/OC to a folder, add OpenCore's EFI/BOOT/BOOTx64.efi from the OpenCore release, and point this script there"
fi

# --- check the USB device -------------------------------------------------------------
[ -b "$DEV" ] || die "$DEV is not a block device"
[ "$(lsblk -dno TYPE "$DEV")" = disk ] || die "$DEV is not a whole disk (give /dev/sdb, not /dev/sdb1)"
ROOTDISK=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null || true)
[ "/dev/$ROOTDISK" != "$DEV" ] || die "$DEV holds your running system's / — wrong disk"
if lsblk -nlo MOUNTPOINT "$DEV" | grep -qxE '/|/boot|/boot/efi|/home'; then die "$DEV has system partitions mounted — wrong disk"; fi
SIZE=$(lsblk -bdno SIZE "$DEV")
[ "$SIZE" -ge 28000000000 ] || die "$DEV is $((SIZE/1000000000)) GB; a 32 GB or bigger stick is needed"
[ "$(lsblk -dno RM "$DEV")" = 1 ] || echo "! $DEV is not marked removable — double-check it is the USB stick"

echo
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINT "$DEV"
echo
read -r -p "ALL DATA ON $DEV WILL BE ERASED. Type ERASE to continue: " ok
[ "$ok" = ERASE ] || die "cancelled"

# --- check Apple still serves the version before erasing anything ---------------------
echo "== looking up Tahoe $VER in Apple's catalog"
python3 "$HERE/fetch_tahoe.py" --list
python3 - "$HERE" "$VER" <<'EOF' || die "Tahoe $VER is not available from Apple any more (see the list above); rerun with a listed version"
import sys; sys.path.insert(0, sys.argv[1]); import fetch_tahoe as f
sys.exit(0 if f.pick(f.installers(), sys.argv[2]) else 1)
EOF

# --- partition and format ---------------------------------------------------------------
echo "== partitioning $DEV"
for p in $(lsblk -nlpo NAME "$DEV" | tail -n +2); do umount "$p" 2>/dev/null || true; done
sgdisk --zap-all "$DEV" >/dev/null
sgdisk -n1:0:+2G -t1:EF00 -c1:OPENCORE -n2:0:0 -t2:0700 -c2:TAHOE "$DEV" >/dev/null
partprobe "$DEV"; sleep 2
P1=$(lsblk -nlpo NAME "$DEV" | sed -n 2p); P2=$(lsblk -nlpo NAME "$DEV" | sed -n 3p)
[ -b "$P1" ] && [ -b "$P2" ] || die "partitions did not appear"
mkfs.vfat -F 32 -n OPENCORE "$P1" >/dev/null
mkfs.exfat -L TAHOE "$P2" >/dev/null 2>&1 || mkfs.exfat -n TAHOE "$P2" >/dev/null

M1=$(mktemp -d); M2=$(mktemp -d)
trap 'sync; umount "$M1" "$M2" 2>/dev/null || true; rmdir "$M1" "$M2" 2>/dev/null || true' EXIT
mount "$P1" "$M1"; mount "$P2" "$M2"

# --- partition 1: OpenCore + recovery ------------------------------------------------------
echo "== copying your OpenCore EFI"
mkdir -p "$M1/EFI"
cp -r "$EFI/OC" "$EFI/BOOT" "$M1/EFI/"
python3 - "$M1/EFI/OC/config.plist" <<'EOF'
# On the USB copy only: verbose boot, and nullarc's PhxBringup off while installing.
import plistlib, sys
p = sys.argv[1]; c = plistlib.load(open(p, "rb"))
g = c.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault("7C436110-AB2A-4BBB-A880-FE41995C9F82", {})
args = g.get("boot-args", "").split()
for a in ("-v", "-phxbringupoff"):
    if a not in args: args.append(a)
g["boot-args"] = " ".join(args)
d = c["NVRAM"].setdefault("Delete", {}).setdefault("7C436110-AB2A-4BBB-A880-FE41995C9F82", [])
if "boot-args" not in d: d.append("boot-args")
for k in c.get("Kernel", {}).get("Add", []):
    if k.get("BundlePath") == "PhxBringup.kext": k["Enabled"] = False
plistlib.dump(c, open(p, "wb"))
print("  USB config.plist: boot-args =", g["boot-args"])
EOF

echo "== downloading Apple's Tahoe recovery image"
WORK=$(mktemp -d)
curl -fsSL -o "$WORK/macrecovery.py" "$MACREC_URL"
( cd "$WORK" && python3 -I macrecovery.py -b "$BOARD" -m 00000000000000000 -os latest download -o "$M1/com.apple.recovery.boot" )
ls "$M1/com.apple.recovery.boot"/*.dmg >/dev/null || die "recovery download failed"
rm -rf "$WORK"

# --- partition 2: the pinned full installer --------------------------------------------------
echo "== downloading the full macOS Tahoe $VER installer (~17 GB) to the stick"
python3 "$HERE/fetch_tahoe.py" --version "$VER" --out "$M2"
cp "$HERE/INSTALL-FROM-RECOVERY.txt" "$M1/"; cp "$HERE/INSTALL-FROM-RECOVERY.txt" "$M2/"
if [ -n "$PI" ]; then
    echo "== osxLOQ post-install app -> TAHOE/osxLOQ"
    bash "$HERE/put-postinstall.sh" "$PI" "$M2" || die "the osxLOQ post-install app could not be put on the stick"
fi

sync
echo
echo "✓ Done. $DEV: OPENCORE (EFI + recovery) and TAHOE ($(cat "$M2/InstallAssistant.txt" | head -1))."
echo "  Boot the laptop from the USB, pick the recovery entry in OpenCore, then follow INSTALL-FROM-RECOVERY.txt."
[ -z "$PI" ] || echo "  After the install, before the first boot: run TAHOE/osxLOQ/osxLOQ Post-Install from the stick's recovery (step 6)."
