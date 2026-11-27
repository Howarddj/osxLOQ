#!/bin/bash
# Build the three Linux GUI apps as single executables (PyInstaller onefile) and package each as a zip.
#
#   apps/build-apps.sh            -> apps/dist/{oc7840hs-setup,tahoe-usb-builder-arch,tahoe-usb-builder}.zip
#
#   oc7840hs-setup           OpenCore Setup (7840HS): the OpenCore kit (opencore-kit/, bundled as is) behind a window
#   tahoe-usb-builder-arch   Tahoe USB Builder for Arch (kit-arch/)
#   tahoe-usb-builder        Tahoe USB Builder for other distros (kit-generic/)
#
# Needs python3 with tkinter (Arch: python + tk; Ubuntu: python3-tk python3-venv). PyInstaller is installed into
# apps/.venv at the pinned version. The binaries need the glibc of the build machine or newer: CI builds on
# Ubuntu 22.04 (glibc 2.35) so they run on Arch and on most current distros.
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

# the kit the setup app bundles: opencore-kit/ without anything a local run left behind
KIT=$WORK/oc-kit; cp -R "$R/opencore-kit" "$KIT"
rm -rf "$KIT/wifi/cache" "$KIT/wifi/kexts" "$KIT/acpi/out" "$KIT/acpi/dump"
find "$KIT" -name __pycache__ -prune -exec rm -rf {} +

build() {   # name entry.py kitdir icon
    local name=$1 entry=$2 kit=$3 icon=$4
    echo "== $name"
    "$V/bin/pyinstaller" --noconfirm --clean --log-level WARN --onefile --windowed --name "$name" \
        --distpath "$WORK/bin" --workpath "$WORK/$name" --specpath "$WORK/$name" \
        --paths "$A/common" --hidden-import systheme \
        --add-data "$kit:kit" --add-data "$icon:." "$entry"
}
package() { # name packaging-dir icon
    local name=$1 pk=$2 icon=$3 d=$OUT/$1
    mkdir -p "$d"
    cp "$WORK/bin/$name" "$d/"; cp "$icon" "$d/icon.png"; cp "$pk"/* "$d/"
    chmod 755 "$d/$name" "$d/install.sh"
    (cd "$OUT" && rm -f "$name.zip" && zip -qr "$name.zip" "$name")
    echo "   $OUT/$name.zip ($(du -h "$OUT/$name.zip" | cut -f1)), version $("$d/$name" --version 2>/dev/null | head -1)"
}

S=$A/oc7840hs-setup; T=$A/tahoe-usb-builder
build oc7840hs-setup         "$S/oc7840hs_setup.py" "$KIT"             "$S/icon.png"
build tahoe-usb-builder-arch "$T/entry_arch.py"     "$T/kit-arch"      "$T/icon.png"
build tahoe-usb-builder      "$T/entry_generic.py"  "$T/kit-generic"   "$T/icon.png"
package oc7840hs-setup         "$S/packaging"         "$S/icon.png"
package tahoe-usb-builder-arch "$T/packaging-arch"    "$T/icon.png"
package tahoe-usb-builder      "$T/packaging-generic" "$T/icon.png"
(cd "$OUT" && sha256sum ./*.zip | sed 's#\./##' > SHA256SUMS)
echo "✓ built: $(cd "$OUT" && ls ./*.zip | tr '\n' ' ')"
