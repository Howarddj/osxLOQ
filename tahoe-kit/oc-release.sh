#!/bin/bash
# Download the official OpenCore release matching the OpenCore this laptop booted with (NVRAM opencore-version,
# REL-XYZ-YYYY-MM-DD), else the latest, and extract files from its X64/EFI tree.
#   oc-release.sh WORKDIR FILE…        e.g. oc-release.sh /tmp/w BOOT/BOOTx64.efi OC/Drivers/OpenHfsPlus.efi
# Each FILE (relative to X64/EFI, case-insensitive) is written to WORKDIR/<its basename>; prints the release tag.
# Used by make-tahoe-usb.sh and fix-stick.sh. Test hook: OC_RELEASE_ZIP (use this zip instead of downloading).
set -euo pipefail
W=$1; shift
OCPKG=https://github.com/acidanthera/OpenCorePkg/releases
mkdir -p "$W"
if [ -n "${OC_RELEASE_ZIP:-}" ]; then
    cp "$OC_RELEASE_ZIP" "$W/oc.zip"; tag=$(basename "$OC_RELEASE_ZIP" | sed -E 's/OpenCore-([0-9.]+)-RELEASE.zip/\1/')
else
    OCVAR=/sys/firmware/efi/efivars/opencore-version-4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102
    tag=""
    [ -r "$OCVAR" ] && tag=$(tail -c +5 "$OCVAR" | tr -d '\0' | grep -oE '^[A-Z]{3}-[0-9]{3}' | sed -E 's/^...-([0-9])([0-9])([0-9])/\1.\2.\3/' || true)
    [ -n "$tag" ] || tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$OCPKG/latest" | sed 's#.*/##')
    [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "✗ could not work out an OpenCore release (got '$tag')" >&2; exit 1; }
    curl -fsSL -o "$W/oc.zip" "$OCPKG/download/$tag/OpenCore-$tag-RELEASE.zip" || { echo "✗ could not download OpenCore $tag" >&2; exit 1; }
fi
python3 - "$W/oc.zip" "$W" "$@" <<'PY' || exit 1
import os, sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); names = {n.lower(): n for n in z.namelist()}
for f in sys.argv[3:]:
    n = names.get(("x64/efi/" + f).lower())
    if not n:
        sys.exit(f"✗ {f} is not in this OpenCore release")
    open(os.path.join(sys.argv[2], os.path.basename(f)), "wb").write(z.read(n))
PY
echo "$tag"
