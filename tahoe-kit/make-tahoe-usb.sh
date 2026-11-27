#!/bin/bash
# Build a bootable macOS Tahoe 26.6.2 installer USB for an OpenCore hackintosh — on Linux (any distribution:
# deps.sh installs the tools with pacman, apt, dnf or zypper, whichever /etc/os-release says this is).
#
#   sudo ./make-tahoe-usb.sh /dev/sdX [EFI] [version] [--postinstall osxLOQ-postinstall.tar.gz] [--ignore-efi-check]
#
#   /dev/sdX   the WHOLE USB stick (32 GB or bigger). EVERYTHING ON IT IS ERASED.
#   EFI        your working OpenCore EFI folder (the one that contains OC/). Optional: if left out,
#              the ESP is found with bootctl, then /efi, /boot, /boot/efi are checked for EFI/OC.
#   version    default 26.6.2 (what nullarc is tested on). "26.6" = newest 26.6.x.
#   The EFI must be ready to boot macOS on this laptop (check_efi.py: AMD patches with the right core count, Lilu,
#   VirtualSMC, every enabled kext present). Prepare it with opencore-kit first; --ignore-efi-check skips that.
#
# The stick ends up with two partitions:
#   1. OPENCORE (FAT32, 2 GB): a copy of your EFI/OC, OpenCore's EFI/BOOT/BOOTx64.efi,
#      and Apple's Tahoe recovery image (com.apple.recovery.boot)
#   2. TAHOE    (exFAT, rest): Apple's full InstallAssistant.pkg for the pinned version (~17 GB)
# Recovery on its own always installs the NEWEST Tahoe (26.7.x); the full package on partition 2 is
# what lets you install exactly 26.6.2. Everything is downloaded from Apple or acidanthera.
#
# Needs: sgdisk, mkfs.vfat, mkfs.exfat, partprobe, curl, python3, lsblk, findmnt — offered if missing (deps.sh).
set -euo pipefail
# --postinstall FILE (or OSXLOQ_POSTINSTALL=FILE): the osxLOQ post-install bundle (CI artifact osxLOQ-postinstall-<commit>;
# get-postinstall.sh fetches it). Its osxLOQ folder goes on the TAHOE partition: the "osxLOQ Post-Install" app, run in
# the stick's recovery after the install and before the first boot, stages the GPU drivers and sets up Realtek Wi-Fi.
PI=${OSXLOQ_POSTINSTALL:-}; IGNORE_EFI=${IGNORE_EFI_CHECK:-}; _a=()
while [ $# -gt 0 ]; do
    case "$1" in --postinstall) PI=${2:-}; shift ;; --postinstall=*) PI=${1#*=} ;; --ignore-efi-check) IGNORE_EFI=1 ;;
                 *) _a+=("$1") ;; esac; shift
done
set -- ${_a[@]+"${_a[@]}"}
# Use the system's own libraries and Python: a terminal started from Steam, umu/Proton or a Flatpak
# leaves these pointing at older bundled copies, which breaks python3 (pyexpat/plistlib) and others.
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH

DEV=${1:-}; EFI=${2:-}; VER=${3:-26.6.2}
HERE=$(cd "$(dirname "$0")" && pwd)
BOARD=Mac-CFF7D910A743CAAF          # OpenCorePkg recovery_urls.txt: Tahoe
MACREC_URL=https://raw.githubusercontent.com/acidanthera/OpenCorePkg/master/Utilities/macrecovery/macrecovery.py
OCPKG=https://github.com/acidanthera/OpenCorePkg/releases

die() { echo "✗ $*" >&2; exit 1; }
ci() { find "$1" -maxdepth 1 -iname "$2" -print -quit 2>/dev/null; }   # case-insensitive lookup (FAT is)
[ -n "$DEV" ] || { sed -n '2,19p' "$0"; exit 1; }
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

# --- dependencies (pacman, apt, dnf or zypper) ------------------------------------------------
. "$HERE/deps.sh"
need_tools python3 sgdisk mkfs.vfat mkfs.exfat partprobe curl lsblk findmnt || die "the tools above are needed"

# --- find and check the OpenCore EFI folder --------------------------------------------------
if [ -z "$EFI" ]; then
    cands=()
    command -v bootctl >/dev/null && cands+=("$(bootctl --print-esp-path 2>/dev/null || true)")
    cands+=(/efi /boot /boot/efi)
    for esp in "${cands[@]}"; do
        [ -n "$esp" ] && [ -d "$esp" ] || continue
        e=$(ci "$esp" EFI); [ -n "$e" ] || continue
        o=$(ci "$e" OC);    [ -n "$o" ] && [ -n "$(ci "$o" OpenCore.efi)" ] && { EFI=$e; break; }
    done
    [ -n "$EFI" ] || die "no EFI/OC/OpenCore.efi found on /efi, /boot or /boot/efi — is the ESP mounted? Pass the EFI folder as the 2nd argument"
    echo "✓ using OpenCore EFI at $EFI"
fi
OC=$(ci "$EFI" OC)
[ -n "$OC" ] && [ -n "$(ci "$OC" OpenCore.efi)" ] || die "$EFI/OC/OpenCore.efi not found — give the EFI folder that contains OC/"
[ -n "$(ci "$OC" config.plist)" ] || die "$OC/config.plist not found"
echo "== is $EFI ready to boot macOS on this laptop?"
if python3 "$HERE/check_efi.py" "$EFI" | sed 's/^ok\t/  ✓ /; s/^warn\t/  ! /; s/^bad\t/  ✗ /'; [ "${PIPESTATUS[0]}" = 0 ]; then :
elif [ -n "$IGNORE_EFI" ]; then echo "! building anyway (--ignore-efi-check): the stick may not start the installer"
else die "this EFI can't boot the macOS installer on this laptop yet (✗ above). Run the OpenCore step first (osxLOQ Setup, or opencore-kit/install-into-efi.sh), or pass --ignore-efi-check"
fi

# The removable-media loader must be OpenCore's. On a Linux ESP, EFI/BOOT/BOOTX64.EFI is usually
# systemd-boot, GRUB, rEFInd or Limine — in that case use the one from the official OpenCore release.
BOOTDIR=$(ci "$EFI" BOOT); BOOTEFI=""
[ -n "$BOOTDIR" ] && BOOTEFI=$(ci "$BOOTDIR" BOOTx64.efi)
NEED_OC_BOOT=""
if [ -z "$BOOTEFI" ]; then
    NEED_OC_BOOT="not present"
elif [ -z "${FORCE_BOOT:-}" ] && grep -aqE 'GNU GRUB|grub_|UEFI SHIM|systemd-boot|LoaderInfo|rEFInd|[Ll]imine|bootmgfw|Windows Boot Manager' "$BOOTEFI"; then
    NEED_OC_BOOT="not OpenCore ($(grep -aoE 'GNU GRUB|UEFI SHIM|systemd-boot|rEFInd|[Ll]imine|Windows Boot Manager' "$BOOTEFI" | head -1))"
fi

# --- check the USB device -------------------------------------------------------------
[ -b "$DEV" ] || die "$DEV is not a block device"
[ "$(lsblk -dno TYPE "$DEV")" = disk ] || die "$DEV is not a whole disk (give /dev/sdb, not /dev/sdb1)"
ROOTDISK=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1 || true)
[ "/dev/$ROOTDISK" != "$DEV" ] || die "$DEV holds your running system's / — wrong disk"
if lsblk -nlo MOUNTPOINT "$DEV" | grep -qxE '/|/boot|/efi|/boot/efi|/home|\[SWAP\]'; then die "$DEV has system partitions in use — wrong disk"; fi
ESPDEV=$(findmnt -no SOURCE --target "$EFI" 2>/dev/null || true)
[ -z "$ESPDEV" ] || [ "/dev/$(lsblk -no PKNAME "$ESPDEV" 2>/dev/null | head -1)" != "$DEV" ] || die "$DEV holds the EFI you are copying from — wrong disk"
SIZE=$(lsblk -bdno SIZE "$DEV")
[ "$SIZE" -ge 28000000000 ] || die "$DEV is $((SIZE/1000000000)) GB; a 32 GB or bigger stick is needed"
[ "$(lsblk -dno RM "$DEV")" = 1 ] || echo "! $DEV is not marked removable — double-check it is the USB stick"

echo
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS "$DEV"
echo
read -r -p "ALL DATA ON $DEV WILL BE ERASED. Type ERASE to continue: " ok
[ "$ok" = ERASE ] || die "cancelled"

# --- downloads that can fail go first, before anything is erased -----------------------------
WORK=$(mktemp -d)
M1=$(mktemp -d); M2=$(mktemp -d)
cleanup() { sync; umount "$M1" "$M2" 2>/dev/null || true; rmdir "$M1" "$M2" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

echo "== looking up Tahoe $VER in Apple's catalog"
python3 "$HERE/fetch_tahoe.py" --list
python3 - "$HERE" "$VER" <<'EOF' || die "Tahoe $VER is not available from Apple any more (see the list above); rerun with a listed version"
import sys; sys.path.insert(0, sys.argv[1]); import fetch_tahoe as f
sys.exit(0 if f.pick(f.installers(), sys.argv[2]) else 1)
EOF

curl -fsSL -o "$WORK/macrecovery.py" "$MACREC_URL" || die "could not download macrecovery.py"

if [ -n "$NEED_OC_BOOT" ]; then
    echo "== EFI/BOOT/BOOTx64.efi is $NEED_OC_BOOT: fetching OpenCore's from the official release"
    # match the OpenCore you booted with (NVRAM opencore-version = REL-XYZ-YYYY-MM-DD), else use the latest
    OCVAR=/sys/firmware/efi/efivars/opencore-version-4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102
    tag=""
    [ -r "$OCVAR" ] && tag=$(tail -c +5 "$OCVAR" | tr -d '\0' | grep -oE '^[A-Z]{3}-[0-9]{3}' | sed -E 's/^...-([0-9])([0-9])([0-9])/\1.\2.\3/' || true)
    [ -n "$tag" ] || tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$OCPKG/latest" | sed 's#.*/##')
    [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not work out an OpenCore release (got '$tag'); put OpenCore's BOOTx64.efi in $EFI/BOOT/ and rerun"
    echo "   OpenCore $tag"
    curl -fsSL -o "$WORK/oc.zip" "$OCPKG/download/$tag/OpenCore-$tag-RELEASE.zip" || die "could not download OpenCore $tag"
    python3 - "$WORK/oc.zip" "$WORK/BOOTx64.efi" <<'EOF' || die "BOOTx64.efi not found in the OpenCore release"
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
n = next(n for n in z.namelist() if n.lower() == "x64/efi/boot/bootx64.efi")
open(sys.argv[2], "wb").write(z.read(n))
EOF
    BOOTEFI="$WORK/BOOTx64.efi"
fi

# --- partition and format ---------------------------------------------------------------
echo "== partitioning $DEV"
for p in $(lsblk -nlpo NAME "$DEV" | tail -n +2); do umount "$p" 2>/dev/null || true; done
sgdisk --zap-all "$DEV" >/dev/null
sgdisk -n1:0:+2G -t1:EF00 -c1:OPENCORE -n2:0:0 -t2:0700 -c2:TAHOE "$DEV" >/dev/null
partprobe "$DEV"; command -v udevadm >/dev/null && udevadm settle || true; sleep 2
P1=$(lsblk -nlpo NAME "$DEV" | sed -n 2p); P2=$(lsblk -nlpo NAME "$DEV" | sed -n 3p)
[ -b "$P1" ] && [ -b "$P2" ] || die "partitions did not appear"
for p in "$P1" "$P2"; do umount "$p" 2>/dev/null || true; done      # in case udisks auto-mounted them
mkfs.vfat -F 32 -n OPENCORE "$P1" >/dev/null
mkfs.exfat -L TAHOE "$P2" >/dev/null
mount "$P1" "$M1"; mount "$P2" "$M2"

# --- partition 1: OpenCore + recovery ------------------------------------------------------
echo "== copying your OpenCore EFI"
mkdir -p "$M1/EFI/BOOT"
cp -r "$OC" "$M1/EFI/OC"
cp "$BOOTEFI" "$M1/EFI/BOOT/BOOTx64.efi"
python3 - "$(ci "$M1/EFI/OC" config.plist)" <<'EOF'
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
( cd "$WORK" && python3 -I macrecovery.py -b "$BOARD" -m 00000000000000000 -os latest download -o "$M1/com.apple.recovery.boot" )
ls "$M1/com.apple.recovery.boot"/*.dmg >/dev/null || die "recovery download failed"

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
echo "✓ Done. $DEV: OPENCORE (EFI + recovery) and TAHOE ($(head -1 "$M2/InstallAssistant.txt"))."
echo "  Boot the laptop from the USB, pick the recovery entry in OpenCore, then follow INSTALL-FROM-RECOVERY.txt."
[ -z "$PI" ] || echo "  After the install, before the first boot: run TAHOE/osxLOQ/osxLOQ Post-Install from the stick's recovery (step 6)."
