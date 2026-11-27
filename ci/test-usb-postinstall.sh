#!/bin/bash
# CI (Ubuntu, sudo): the Tahoe USB Builder's post-install step with the bundle the macOS job built.
#   sudo ci/test-usb-postinstall.sh <repo root> <osxLOQ-postinstall.tar.gz>
# For both kits: make-tahoe-usb.sh accepts and checks the bundle before erasing anything; put-postinstall.sh unpacks it
# onto a real exFAT filesystem (loop image, like the stick's TAHOE partition) and verifies it; after unmount + mount the
# files still match (SHA256SUMS, the app binary byte for byte with the bundle).
set -uo pipefail
R=$(cd "${1:-.}" && pwd); PI=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
T=$(mktemp -d); trap 'umount "$T/mnt" 2>/dev/null; rm -rf "$T"' EXIT
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
tar -xzf "$PI" -C "$T" osxLOQ/VERSION "osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install" && ok "bundle: $(cat "$T/osxLOQ/VERSION")"
truncate -s 1G "$T/img"; mkfs.exfat -L TAHOE "$T/img" >/dev/null; mkdir "$T/mnt"
for kit in kit-arch kit-generic; do
    K="$R/apps/tahoe-usb-builder/$kit"
    o=$(bash "$K/make-tahoe-usb.sh" /dev/nonexistent /tmp --postinstall "$PI" 2>&1)
    grep -q "✓ osxLOQ post-install bundle" <<<"$o" && ok "$kit: make-tahoe-usb.sh accepts the real bundle" || bad "$kit: bundle check" "$o"
    mount -o loop "$T/img" "$T/mnt" || { bad "$kit: mount the exFAT image"; continue; }
    [ "$(findmnt -no FSTYPE "$T/mnt")" = exfat ] && ok "$kit: TAHOE image is exFAT" || bad "$kit: filesystem type"
    o=$(bash "$K/put-postinstall.sh" "$PI" "$T/mnt" 2>&1) && ok "$kit: put-postinstall.sh: $(tail -1 <<<"$o")" || bad "$kit: put-postinstall.sh" "$o"
    umount "$T/mnt"; mount -o loop "$T/img" "$T/mnt"
    (cd "$T/mnt/osxLOQ" && sha256sum -c --quiet SHA256SUMS) && ok "$kit: after remount, every file matches SHA256SUMS" || bad "$kit: SHA256SUMS after remount"
    cmp -s "$T/osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install" "$T/mnt/osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install" \
        && ok "$kit: app binary identical to the bundle's" || bad "$kit: app binary differs"
    [ -f "$T/mnt/osxLOQ/README.txt" ] && [ -f "$T/mnt/osxLOQ/firstboot/com.osxloq.firstboot.plist" ] && ok "$kit: README and first-boot files present" || bad "$kit: files"
    umount "$T/mnt"
done
echo "== USB post-install step: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
