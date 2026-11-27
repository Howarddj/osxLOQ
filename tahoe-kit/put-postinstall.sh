#!/bin/bash
# Put the osxLOQ post-install bundle's osxLOQ folder onto the stick's TAHOE partition (exFAT) and verify it there.
#   put-postinstall.sh osxLOQ-postinstall.tar.gz /path/to/mounted/TAHOE
# make-tahoe-usb.sh calls this; CI runs it on a loop-mounted exFAT image with the bundle the Mac build made.
set -euo pipefail
PI=$1; M=$2
die() { echo "✗ $*" >&2; exit 1; }
[ -f "$PI" ] && [ -d "$M" ] || die "usage: put-postinstall.sh BUNDLE.tar.gz MOUNTPOINT"
rm -rf "$M/osxLOQ"
# exFAT has no owners, modes or links: don't try to restore them (the payload inside stays a tarball, with its modes)
tar -xzf "$PI" -C "$M" --no-same-owner --no-same-permissions || die "unpacking the post-install bundle onto the stick failed"
(cd "$M/osxLOQ" && sha256sum -c --quiet SHA256SUMS) || die "the post-install files on the stick do not match their SHA256SUMS"
app="$M/osxLOQ/osxLOQ Post-Install.app/Contents"
[ -f "$app/MacOS/osxLOQ Post-Install" ] && [ -f "$app/Info.plist" ] && [ -f "$app/_CodeSignature/CodeResources" ] \
    || die "the app on the stick is incomplete"
sync
echo "✓ $(cat "$M/osxLOQ/VERSION") on the stick ($(du -sh "$M/osxLOQ" | cut -f1))"
