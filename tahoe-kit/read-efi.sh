#!/bin/bash
# Copy what osxLOQ Setup inspects from an EFI folder that only root can read (an ESP mounted with umask=0077, as
# systemd and many distributions do) into a folder the user owns. Nothing on the ESP changes.
#   read-efi.sh /efi/EFI DEST USER        (as root: osxLOQ Setup runs it through pkexec)
# DEST gets OC/ (without OC/Resources: picker themes, often large) and BOOT/; DEST must exist and belong to USER.
set -euo pipefail
SRC=$1; DEST=$2; U=$3
[ -d "$SRC" ] || { echo "✗ $SRC does not exist"; exit 1; }
[ -d "$DEST" ] && [ "$(stat -c %U "$DEST")" = "$U" ] || { echo "✗ $DEST must be an existing folder of $U"; exit 1; }
n=0
while IFS= read -r -d '' x; do
    cp -r "$x" "$DEST/"; n=$((n + 1))
done < <(find "$SRC" -mindepth 1 -maxdepth 1 \( -iname OC -o -iname BOOT \) -print0)
[ $n -gt 0 ] || { echo "✗ no OC or BOOT folder in $SRC"; exit 1; }
find "$DEST" -mindepth 2 -maxdepth 2 -iname Resources -type d -exec rm -rf {} + 2>/dev/null || true
chown -R "$U": "$DEST"; chmod -R u+rwX,go-rwx "$DEST"
echo "✓ read $SRC ($(du -sh "$DEST" | cut -f1) copied for checking; nothing on the ESP changed)"
