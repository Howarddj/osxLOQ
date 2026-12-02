#!/bin/bash
# Download PartMgr.efi, the Partition Manager in the OpenCore picker, from its own repository's release, pinned by
# version and SHA-256 (https://github.com/Howarddj/opencore-partmgr: source, tests, CI-built release binaries).
#
#   ./partmgr/fetch-partmgr.sh        -> partmgr/PartMgr.efi   (install-into-efi.sh and apps/build-apps.sh run it)
#
# An already-downloaded file is reused when its SHA-256 matches. Nothing outside partmgr/ is touched.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
VERSION=1.1
SHA256=0cda1bf5c074bdb8bc463c97451c5f5c10dfdb6618f7630fe4a9c5975c7414c0
URL=https://github.com/Howarddj/opencore-partmgr/releases/download/v$VERSION/PartMgr.efi
OUT=$HERE/PartMgr.efi

die() { echo "✗ $*" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
if [ -f "$OUT" ] && [ "$(sha "$OUT")" = "$SHA256" ]; then echo "✓ PartMgr.efi $VERSION (SHA-256 checked)"; exit 0; fi
. "$HERE/../deps.sh"
if [ -n "$(deps_missing curl)" ]; then [ "$(id -u)" = 0 ] && DEPS_YES=1 need_tools curl || die "curl is needed"; fi
echo "== downloading PartMgr.efi $VERSION"
curl -fsSL --retry 3 -o "$OUT.part" "$URL" || { rm -f "$OUT.part"; die "could not download $URL"; }
[ "$(sha "$OUT.part")" = "$SHA256" ] || { rm -f "$OUT.part"; die "PartMgr.efi: SHA-256 mismatch (expected $SHA256)"; }
mv "$OUT.part" "$OUT"
echo "✓ PartMgr.efi $VERSION (SHA-256 checked)"
