#!/bin/bash
# Build osxLOQ Setup, the Linux GUI app, as one executable (PyInstaller onefile), and package it as a zip.
#
#   apps/build-apps.sh            -> apps/dist/osxloq-setup.zip (+ SHA256SUMS)
#
# It bundles the two kits as they are in the repository: opencore-kit/ (kit/opencore) and tahoe-kit/ (kit/tahoe),
# with the pinned Partition Manager release (opencore-kit/partmgr/fetch-partmgr.sh) downloaded into kit/opencore/partmgr.
# Needs python3 with tkinter (Arch: python + tk; Ubuntu: python3-tk python3-venv). PyInstaller is installed into
# apps/.venv at the pinned version. The binary needs the glibc of the build machine or newer: CI builds on
# Ubuntu 22.04 (glibc 2.35) so it runs on Arch and on most current distros.
set -euo pipefail
A=$(cd "$(dirname "$0")" && pwd); R=$(dirname "$A")
PYINSTALLER=6.22.3
OUT=$A/dist; WORK=$A/build
die() { echo "✗ $*" >&2; exit 1; }

python3 -c 'import tkinter' 2>/dev/null || die "python3 has no tkinter (Arch: sudo pacman -S tk; Ubuntu: sudo apt install python3-tk)"
V=$A/.venv
if [ ! -x "$V/bin/pyinstaller" ] || [ "$("$V/bin/pyinstaller" --version 2>/dev/null)" != "$PYINSTALLER" ]; then
    python3 -m venv "$V" || die "python3 -m venv failed (Ubuntu: sudo apt install python3-venv)"
    "$V/bin/pip" install -q "pyinstaller==$PYINSTALLER"
fi
"$V/bin/python" -c 'import tkinter' || die "the venv's python has no tkinter"
rm -rf "$OUT" "$WORK"; mkdir -p "$OUT" "$WORK"

# the Partition Manager (pinned release of github.com/Howarddj/opencore-partmgr), so the app installs it without a download
bash "$R/opencore-kit/partmgr/fetch-partmgr.sh" || die "could not fetch PartMgr.efi"

# the kits, without anything a local run left behind
KIT=$WORK/kit; mkdir -p "$KIT"
cp -R "$R/opencore-kit" "$KIT/opencore"; cp -R "$R/tahoe-kit" "$KIT/tahoe"
rm -f "$KIT/opencore/partmgr/PartMgr.efi.part"
rm -rf "$KIT/opencore/wifi/cache" "$KIT/opencore/wifi/kexts" "$KIT/opencore/acpi/out" "$KIT/opencore/acpi/dump"
find "$KIT" -name __pycache__ -prune -exec rm -rf {} +
cmp -s "$KIT/opencore/deps.sh" "$KIT/tahoe/deps.sh" || die "opencore-kit/deps.sh and tahoe-kit/deps.sh differ"

N=osxloq-setup; S=$A/osxloq-setup
echo "== $N"
"$V/bin/pyinstaller" --noconfirm --clean --log-level WARN --onefile --windowed --name "$N" \
    --distpath "$WORK/bin" --workpath "$WORK/$N" --specpath "$WORK/$N" \
    --paths "$A/common" --hidden-import systheme \
    --add-data "$KIT:kit" --add-data "$S/icon.png:." "$S/osxloq_setup.py"
d=$OUT/$N; mkdir -p "$d"
cp "$WORK/bin/$N" "$d/"; cp "$S/icon.png" "$d/icon.png"; cp "$S"/packaging/* "$d/"
chmod 755 "$d/$N" "$d/install.sh"
(cd "$OUT" && rm -f "$N.zip" && zip -qr "$N.zip" "$N")
echo "   $OUT/$N.zip ($(du -h "$OUT/$N.zip" | cut -f1)), version $("$d/$N" --version 2>/dev/null | head -1)"
(cd "$OUT" && sha256sum ./*.zip | sed 's#\./##' > SHA256SUMS)
echo "✓ built: $(cd "$OUT" && ls ./*.zip | tr '\n' ' ')"
