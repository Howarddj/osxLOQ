#!/bin/bash
# Download and stage the Realtek rtw89 Wi-Fi kexts (RTL8852BE and the other cards AirPort_RTW89 matches), pinned by
# version and SHA-256. Run from Arch (or any Linux/macOS with curl, unzip, sha256sum or shasum).
#
#   ./wifi/fetch-realtek-wifi.sh            -> wifi/kexts/{OwlyAirLinkBridge,IOSkywalkFamily,IO80211FamilyLegacy,AirPort_RTW89}.kext
#
#   AirPort_RTW89 0.8.0-tools   FranciumOS-org/AirPort_RTW89 release v0.8.0-BETA (GPL-2.0): the driver, with its IO80211
#                         front (AirPortRTW89Front) inside it and RTLAirLink's OwlyAirLinkBridge, copied out because
#                         it must load on its own before the Wi-Fi family
#   IOSkywalkFamily 1.2.0 \  OpenCore Legacy Patcher payloads, at the commit AirPort_RTW89's installer pins: Ventura's
#   IO80211FamilyLegacy 1.0.0 /  Wi-Fi stack, which the driver needs (Sonoma and later dropped it). AirPortBrcmNIC
#                         (Broadcom only) is left out of IO80211FamilyLegacy, as the driver's installer does.
#   AMFIPass 1.4.1 is already in EFI-additions/OC/Kexts (same file as the OCLP payload).
# Already-downloaded files are reused when their SHA-256 matches. Nothing outside wifi/ is touched.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
CACHE=$HERE/cache; OUT=$HERE/kexts
OCLP=https://github.com/dortania/OpenCore-Legacy-Patcher/raw/d9604c36a432eaf243ea18659ff4d208187452d7/payloads/Kexts
RTW=https://github.com/FranciumOS-org/AirPort_RTW89/releases/download/v0.8.0-BETA
# file  sha256  url
FILES="AirPort_RTW89-0.8.0-tools.zip 3cc82cd351840139c95aa90e5148f7a442b53b1a8db2660ed87ce297663ed39d $RTW/AirPort_RTW89-0.8.0-tools.zip
IOSkywalkFamily-v1.2.0.zip 1e12b7ef42f55b39ea54ada97b46331220668b2c48a28656e9875c5145fe2479 $OCLP/Wifi/IOSkywalkFamily-v1.2.0.zip
IO80211FamilyLegacy-v1.0.0.zip e681dcc76a2cd2cea4b0ad5f27a3c816055fde3cdccd890dd10a3e2c84e96d93 $OCLP/Wifi/IO80211FamilyLegacy-v1.0.0.zip"

die() { echo "✗ $*" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
. "$HERE/../deps.sh"
if [ -n "$(deps_missing curl unzip)" ]; then [ "$(id -u)" = 0 ] && DEPS_YES=1 need_tools curl unzip || die "curl and unzip are needed: $(deps_missing curl unzip | awk '{print $2}' | tr '\n' ' ')"; fi
mkdir -p "$CACHE"
while read -r f want url; do
    [ -n "$f" ] || continue
    if [ ! -f "$CACHE/$f" ] || [ "$(sha "$CACHE/$f")" != "$want" ]; then
        echo "== downloading $f"
        curl -fL --retry 3 -o "$CACHE/$f.part" "$url" || die "could not download $url"
        mv "$CACHE/$f.part" "$CACHE/$f"
    fi
    [ "$(sha "$CACHE/$f")" = "$want" ] || die "$f: SHA-256 mismatch (expected $want). Delete $CACHE/$f and retry."
done <<< "$FILES"
echo "✓ AirPort_RTW89 0.8.0-tools, IOSkywalkFamily 1.2.0, IO80211FamilyLegacy 1.0.0 (SHA-256 checked)"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
for z in "$CACHE"/AirPort_RTW89-0.8.0-tools.zip "$CACHE"/IOSkywalkFamily-v1.2.0.zip "$CACHE"/IO80211FamilyLegacy-v1.0.0.zip; do
    unzip -qo "$z" -d "$T"
done
rm -rf "$OUT"; mkdir -p "$OUT"
cp -R "$T/AirPort_RTW89.kext" "$T/IOSkywalkFamily.kext" "$T/IO80211FamilyLegacy.kext" "$OUT/"
cp -R "$OUT/AirPort_RTW89.kext/Contents/PlugIns/OwlyAirLinkBridge.kext" "$OUT/"
rm -rf "$OUT/IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext"
rmdir "$OUT/IO80211FamilyLegacy.kext/Contents/PlugIns" 2>/dev/null || true
find "$OUT" \( -name '._*' -o -name .DS_Store -o -name __MACOSX \) -prune -exec rm -rf {} +    # FAT: OpenCore would read them
for k in AirPort_RTW89 IOSkywalkFamily IO80211FamilyLegacy OwlyAirLinkBridge; do
    [ -f "$OUT/$k.kext/Contents/MacOS/$k" ] || die "$k.kext has no executable after unpacking"
done
[ -f "$OUT/AirPort_RTW89.kext/Contents/PlugIns/AirPortRTW89Front.kext/Contents/MacOS/AirPortRTW89Front" ] \
    || die "AirPort_RTW89.kext lacks its AirPortRTW89Front plugin"
cp "$HERE/LICENSE-AirPort_RTW89" "$OUT/"
# run as root from install-into-efi.sh (sudo/pkexec): give the cache back to the user whose kit folder this is
[ -n "${SUDO_USER:-}" ] && [ "$(id -u)" = 0 ] && chown -R "$SUDO_USER": "$CACHE" "$OUT" 2>/dev/null || true
echo "✓ staged in $OUT: $(cd "$OUT" && ls -d *.kext | tr '\n' ' ')"
