#!/bin/bash
# The firmware's boot option for the internal OpenCore: show it, or (re)create it when it is missing.
#   boot-entry.sh EFI_DIR [--check]        (as root to create; EFI_DIR is the folder that contains OC/, e.g. /efi/EFI)
# It is created as "OpenCore" -> \EFI\OC\OpenCore.efi on the partition EFI_DIR is on, and put first in BootOrder only
# when no OpenCore option was there before, else in the place of the stale one. Nothing else in the boot order changes.
# Booting a USB stick whose OpenCore has LauncherOption Full/Short rewrites the "OpenCore" option to the stick; with the
# stick removed, the firmware deletes it. Sticks built by osxLOQ Setup no longer do this; this script brings it back.
# Test hooks: EFIBOOTMGR (a command used instead of efibootmgr), BOOT_ENTRY_DEV (the partition, e.g. /dev/nvme0n1p1),
# BOOT_ENTRY_PARTUUID.
set -euo pipefail
EFI=${1:?usage: boot-entry.sh EFI_DIR [--check]}; MODE=${2:-}
EBM=${EFIBOOTMGR:-efibootmgr}
command -v "${EBM%% *}" >/dev/null || { echo "✗ efibootmgr is not installed"; exit 1; }
[ -d /sys/firmware/efi ] || [ -n "${EFIBOOTMGR:-}" ] || { echo "✗ this system was not started in UEFI mode"; exit 1; }

oc=$(find "$EFI" -mindepth 1 -maxdepth 1 -iname OC -type d | head -1)
[ -n "$oc" ] && [ -n "$(find "$oc" -maxdepth 1 -iname OpenCore.efi | head -1)" ] || { echo "✗ no OC/OpenCore.efi in $EFI"; exit 1; }
dev=${BOOT_ENTRY_DEV:-$(findmnt -no SOURCE -T "$EFI")}
[ -b "$dev" ] || [ -n "${BOOT_ENTRY_DEV:-}" ] || { echo "✗ $EFI is not on a disk partition ($dev)"; exit 1; }
name=$(basename "$dev")
if [ -n "${BOOT_ENTRY_DEV:-}" ]; then
    disk=${dev%p[0-9]*}; [ "$disk" = "$dev" ] && disk=${dev%%[0-9]*}; part=${dev##*[!0-9]}
else
    disk=/dev/$(lsblk -no PKNAME "$dev" | head -1); part=$(cat "/sys/class/block/$name/partition")
fi
# the ESP's PARTUUID ties an option to this partition (efibootmgr -v shows HD(n,GPT,<partuuid>,...))
puuid=${BOOT_ENTRY_PARTUUID:-$(lsblk -no PARTUUID "$dev" 2>/dev/null | head -1 || true)}

list=$($EBM -v 2>/dev/null || $EBM)
# ours: OpenCore.efi on this partition (by PARTUUID; without one, any option that is not on a USB device)
mine=$(grep -i 'EFI\\OC\\OpenCore.efi' <<<"$list" | if [ -n "$puuid" ]; then grep -i -- "$puuid"; else grep -v 'USB('; fi || true)
if [ -n "$mine" ]; then
    echo "✓ the firmware has an OpenCore boot option for $dev:"; sed 's/^/  /' <<<"$mine" | cut -c1-160
    exit 0
fi
others=$(grep -i 'OpenCore\|EFI\\OC\\' <<<"$list" || true)
echo "! no boot option starts \\EFI\\OC\\OpenCore.efi on $dev (partition $part of $disk)"
[ -n "$others" ] && { echo "  options that point elsewhere (a USB stick that was removed, another disk):"; sed 's/^/    /' <<<"$others" | cut -c1-160; }
[ "$MODE" = --check ] && exit 2
[ "$(id -u)" = 0 ] || [ -n "${EFIBOOTMGR:-}" ] || { echo "✗ creating it needs root"; exit 1; }

order=$($EBM | sed -n 's/^BootOrder: //p')
$EBM --create --disk "$disk" --part "$part" --label OpenCore --loader '\EFI\OC\OpenCore.efi' >/dev/null   # efibootmgr puts it first
stale=$(grep -io '^Boot[0-9A-F]\{4\}' <<<"$others" | head -1 | cut -c5- || true)
if [ -n "$stale" ] && [ -n "$order" ] && [[ ",$order," == *",$stale,"* ]]; then
    new=$($EBM | sed -n 's/^BootOrder: //p'); id=${new%%,*}
    $EBM --bootorder "$(sed "s/\(^\|,\)$stale\(,\|$\)/\1$id\2/" <<<"$order")" >/dev/null   # ours takes the stale option's place
    echo "✓ created the OpenCore boot option (Boot$id) in the place of Boot$stale, which points elsewhere"
else
    echo "✓ created the OpenCore boot option and put it first (it was missing)"
fi
$EBM | grep -i "OpenCore" | sed 's/^/  /'
