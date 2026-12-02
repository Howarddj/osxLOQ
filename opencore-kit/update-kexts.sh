#!/bin/bash
# Replace kexts in an EFI with downloaded ones (osxLOQ Setup's Updates page stages and verifies them first).
#   update-kexts.sh EFI_DIR STAGING [check_efi.py]       (as root when the ESP is root-only: osxLOQ Setup uses pkexec)
# STAGING holds <Name>.kext folders; each replaces EFI/OC/Kexts/<Name>.kext (only kexts already in the EFI: config.plist
# entries stay as they are). Before anything changes the whole EFI folder is saved to ~/EFI-backup-<date>.tar.gz (the
# Restore page lists it). With check_efi.py the EFI is checked before and after; anything the check now finds wrong that
# it did not before (a plugin the config enables that the new version dropped, say) puts the backup back.
set -euo pipefail
EFI=${1:?usage: update-kexts.sh EFI_DIR STAGING [check_efi.py]}; ST=${2:?staging folder}; CHK=${3:-}
oc=$(find "$EFI" -mindepth 1 -maxdepth 1 -iname OC -type d | head -1)
kd=$(find "${oc:-/nonexistent}" -mindepth 1 -maxdepth 1 -iname Kexts -type d 2>/dev/null | head -1)
[ -n "$kd" ] || { echo "✗ no OC/Kexts in $EFI"; exit 1; }
mapfile -t NEW < <(find "$ST" -mindepth 1 -maxdepth 1 -name '*.kext' -type d -printf '%f\n' | sort)
[ ${#NEW[@]} -gt 0 ] || { echo "✗ nothing staged in $ST"; exit 1; }
for k in "${NEW[@]}"; do
    [ -f "$ST/$k/Contents/Info.plist" ] || { echo "✗ $k has no Contents/Info.plist: not a kext"; exit 1; }
    [ -d "$kd/$k" ] || { echo "✗ $k is not in $kd: only kexts already in the EFI are updated"; exit 1; }
done

bad_list() { [ -n "$CHK" ] && python3 "$CHK" "$EFI" 2>/dev/null | awk -F'\t' '$1=="bad"{print $2}' | sort || true; }
before=$(bad_list)

U=${SUDO_USER:-${PKEXEC_UID:+$(getent passwd "$PKEXEC_UID" | cut -d: -f1)}}; U=${U:-$(id -un)}
H=$(getent passwd "$U" | cut -d: -f6)
BK="$H/EFI-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
tar -czf "$BK" -C "$(dirname "$EFI")" "$(basename "$EFI")" && chown "$U": "$BK" 2>/dev/null || true
echo "✓ backup: $BK"

for k in "${NEW[@]}"; do
    old=$(python3 -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1],'rb')); print(d.get('CFBundleShortVersionString') or d.get('CFBundleVersion'))" "$kd/$k/Contents/Info.plist" 2>/dev/null || echo "?")
    new=$(python3 -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1],'rb')); print(d.get('CFBundleShortVersionString') or d.get('CFBundleVersion'))" "$ST/$k/Contents/Info.plist" 2>/dev/null || echo "?")
    rm -rf "$kd/$k.new"; cp -R "$ST/$k" "$kd/$k.new"
    rm -rf "$kd/$k"; mv "$kd/$k.new" "$kd/$k"
    echo "✓ ${k%.kext} $old -> $new"
done
sync

if [ -n "$CHK" ]; then
    after=$(bad_list)
    added=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed '/^$/d')
    if [ -n "$added" ]; then
        echo "✗ after the update the EFI check finds:"; printf '%s\n' "$added" | sed 's/^/    /'
        rm -rf "$oc"; tar -xzf "$BK" -C "$(dirname "$EFI")"
        echo "✗ put the backup back: the kexts are as they were"; exit 1
    fi
    echo "✓ EFI check: nothing new is wrong"
fi
echo "✓ updated ${#NEW[@]} kext(s). They load from the next boot."
