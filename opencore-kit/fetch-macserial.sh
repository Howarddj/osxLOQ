#!/bin/bash
# Fetch macserial (Apple serial numbers for an SMBIOS model) from the OpenCore release matching the OpenCore this
# laptop booted with (NVRAM opencore-version), else the latest. Used by update_config.py --tahoe-fixes.
#   fetch-macserial.sh WORKDIR          -> WORKDIR/macserial (prints its path)
# Test hook: OC_RELEASE_ZIP (use this zip instead of downloading).
set -euo pipefail
W=$1; mkdir -p "$W"
OCPKG=https://github.com/acidanthera/OpenCorePkg/releases
if [ -n "${OC_RELEASE_ZIP:-}" ]; then
    cp "$OC_RELEASE_ZIP" "$W/oc.zip"
else
    OCVAR=/sys/firmware/efi/efivars/opencore-version-4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102
    tag=""
    [ -r "$OCVAR" ] && tag=$(tail -c +5 "$OCVAR" | tr -d '\0' | grep -oE '^[A-Z]{3}-[0-9]{3}' | sed -E 's/^...-([0-9])([0-9])([0-9])/\1.\2.\3/' || true)
    [ -n "$tag" ] || tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$OCPKG/latest" | sed 's#.*/##')
    [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "✗ could not work out an OpenCore release (got '$tag')" >&2; exit 1; }
    curl -fsSL -o "$W/oc.zip" "$OCPKG/download/$tag/OpenCore-$tag-RELEASE.zip" || { echo "✗ could not download OpenCore $tag" >&2; exit 1; }
fi
unzip -p "$W/oc.zip" Utilities/macserial/macserial.linux > "$W/macserial" || { echo "✗ no macserial in the OpenCore release" >&2; exit 1; }
chmod 755 "$W/macserial"; rm -f "$W/oc.zip"
echo "$W/macserial"
