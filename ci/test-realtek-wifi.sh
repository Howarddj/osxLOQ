#!/bin/bash
# CI: the OpenCore kit's Realtek Wi-Fi option (AirPort_RTW89 for the RTL8852BE) on a scratch EFI, on Linux as on Arch.
#   sudo ci/test-realtek-wifi.sh <repo root>
# EFI = OpenCore 1.0.8's Docs/Sample.plist + the kit's kexts; lspci is faked (an RTL8852BE, then an Intel card).
# Checks: install-into-efi.sh fetches the pinned kexts and wires them in; the Kernel -> Add order AirPort_RTW89 needs;
# the Kernel -> Block entry; boot-args; every enabled kext's files exist; AirPortBrcmNIC is gone; OpenCore's own
# ocvalidate passes; a second run changes nothing; --realtek-wifi no switches it all off again (ocvalidate again).
set -uo pipefail
R=$(cd "${1:-.}" && pwd); KIT0="$R/opencore-kit"
OC_VER=1.0.8; OC_SHA=2011e8b7216ecb2645d97ea710df965947edd406846e92050b9bc4190be6d27b
T=$(mktemp -d /tmp/rtw-test.XXXXXX); trap 'rm -rf "$T"' EXIT
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }

# OpenCore release: Sample.plist + ocvalidate (cached by the workflow in $OC_CACHE)
C=${OC_CACHE:-$T}; Z="$C/OpenCore-$OC_VER-RELEASE.zip"; mkdir -p "$C"
[ -f "$Z" ] || curl -fsSL --retry 3 -o "$Z" "https://github.com/acidanthera/OpenCorePkg/releases/download/$OC_VER/OpenCore-$OC_VER-RELEASE.zip"
[ "$(sha256sum "$Z" | cut -d' ' -f1)" = "$OC_SHA" ] || { echo "OpenCore zip SHA-256 mismatch"; exit 1; }
unzip -qo "$Z" Docs/Sample.plist Utilities/ocvalidate/ocvalidate.linux -d "$T/oc"; OCV="$T/oc/Utilities/ocvalidate/ocvalidate.linux"; chmod +x "$OCV"

# the kit, copied (it writes wifi/cache and wifi/kexts next to itself), with one placeholder SSDT so the installer runs
KIT="$T/kit"; cp -R "$KIT0" "$KIT"; mkdir -p "$KIT/acpi/out"; printf 'DSDT' > "$KIT/acpi/out/SSDT-CI.aml"
[ -n "${RTW_CACHE:-}" ] && [ -d "$RTW_CACHE" ] && mkdir -p "$KIT/wifi/cache" && cp "$RTW_CACHE"/*.zip "$KIT/wifi/cache/" 2>/dev/null
EFI="$T/esp/EFI"; mkdir -p "$EFI/OC/Kexts" "$EFI/BOOT"; cp "$T/oc/Docs/Sample.plist" "$EFI/OC/config.plist"
mkdir -p "$T/bin"
fake_lspci() { printf '#!/bin/sh\necho "%s"\n' "$1" > "$T/bin/lspci"; chmod 755 "$T/bin/lspci"; }
export PATH="$T/bin:$PATH" HOME="$T"
fake_lspci '04:00.0 Network controller [0280]: Realtek Semiconductor Co., Ltd. RTL8852BE PCIe 802.11ax Wireless Network Controller [10ec:b852]'

echo "== install-into-efi.sh, RTL8852BE on lspci (auto)"
"$KIT/install-into-efi.sh" "$EFI" > "$T/run1.log" 2>&1; rc=$?
sed 's/^/      | /' "$T/run1.log" | grep -v '^      |   [+-] \|ACPI->Add' | head -60
[ $rc = 0 ] && ok "install-into-efi.sh exits 0" || bad "install-into-efi.sh exits 0 (rc $rc)"
grep -q "Realtek Wi-Fi card found" "$T/run1.log" && ok "auto detects the RTL8852BE (10ec:b852)" || bad "auto detection"
[ -n "${RTW_CACHE:-}" ] && mkdir -p "$RTW_CACHE" && cp "$KIT"/wifi/cache/*.zip "$RTW_CACHE/" 2>/dev/null   # for the next CI run
grep -q "SHA-256 checked" "$T/run1.log" && ok "pinned downloads verified" || bad "pinned downloads verified"

check_cfg() {   # mode: on | off
python3 - "$EFI" "$1" <<'EOF'
import os, plistlib, sys
efi, mode = sys.argv[1], sys.argv[2]
oc = os.path.join(efi, "OC"); c = plistlib.load(open(os.path.join(oc, "config.plist"), "rb"))
add = c["Kernel"]["Add"]; paths = [e["BundlePath"] for e in add]; on = {e["BundlePath"]: e.get("Enabled") for e in add}
fails = []
def need(cond, what):
    print(("ok    " if cond else "FAIL  ") + what); cond or fails.append(what)
W = ["OwlyAirLinkBridge.kext", "IOSkywalkFamily.kext", "IO80211FamilyLegacy.kext", "AMFIPass.kext",
     "AirPort_RTW89.kext", "AirPort_RTW89.kext/Contents/PlugIns/AirPortRTW89Front.kext"]
blk = [b for b in c["Kernel"].get("Block", []) if b.get("Identifier") == "com.apple.iokit.IOSkywalkFamily"]
args = c["NVRAM"]["Add"]["7C436110-AB2A-4BBB-A880-FE41995C9F82"].get("boot-args", "").split()
if mode == "on":
    need(all(w in paths for w in W), "Kernel -> Add has the six Wi-Fi entries")
    idx = [paths.index(w) for w in W if w in paths]
    need(idx == sorted(idx) and paths.index("Lilu.kext") < idx[0],
         "order: Lilu < OwlyAirLinkBridge < IOSkywalkFamily < IO80211FamilyLegacy < AMFIPass < AirPort_RTW89 < front")
    need(all(on.get(w) for w in W), "all six enabled")
    need(len(blk) == 1 and blk[0]["Enabled"] and blk[0]["Strategy"] == "Exclude" and blk[0]["MinKernel"] == "23.0.0",
         "Kernel -> Block: Apple's IOSkywalkFamily excluded from Darwin 23")
    need("-broadtekp2poff" in args and "-amfipassbeta" in args, "boot-args: -broadtekp2poff and -amfipassbeta")
    need(c["Misc"]["Security"]["SecureBootModel"] == "Disabled", "SecureBootModel Disabled")
    need(not any(e.get("Enabled") for e in add if e["BundlePath"].startswith(("itlwm", "IntelBluetooth"))),
         "Intel Wi-Fi/Bluetooth kexts off (no Intel card)")
    need(paths.index("AirPort_RTW89.kext") < paths.index("PhxBringup.kext"), "Wi-Fi loads before nullarc's PhxBringup")
else:
    need(not any(on.get(w) for w in W if w != "AMFIPass.kext"), "--realtek-wifi no: the five Wi-Fi entries are off")
    need(on.get("AMFIPass.kext") is True, "AMFIPass stays on (nullarc needs it)")
    need(not blk or not blk[0]["Enabled"], "the IOSkywalkFamily block is off (Apple's Skywalk back)")
    need("-broadtekp2poff" not in args and "-amfipassbeta" in args, "boot-args: -broadtekp2poff out, -amfipassbeta kept")
# every enabled entry points at real files (OpenCore stops on a missing kext)
missing = []
for e in add:
    if not e.get("Enabled"): continue
    b = os.path.join(oc, "Kexts", e["BundlePath"])
    for rel in (e.get("PlistPath"), e.get("ExecutablePath")):
        if rel and not os.path.isfile(os.path.join(b, rel)): missing.append(e["BundlePath"] + "/" + rel)
need(not missing, "every enabled Kernel -> Add entry's Info.plist and executable exist" + (": missing " + ", ".join(missing) if missing else ""))
need(not os.path.exists(os.path.join(oc, "Kexts", "IO80211FamilyLegacy.kext", "Contents", "PlugIns", "AirPortBrcmNIC.kext")),
     "AirPortBrcmNIC.kext (Broadcom) not in IO80211FamilyLegacy")
junk = [os.path.join(r, f) for r, d, fs in os.walk(os.path.join(oc, "Kexts")) for f in fs + d if f.startswith("._") or f in (".DS_Store", "__MACOSX")]
need(not junk, "no macOS metadata files on the FAT volume")
sys.exit(1 if fails else 0)
EOF
}
o=$(check_cfg on); echo "$o"; N=$((N+$(grep -c '^ok\|^FAIL' <<<"$o"))); FAILS=$((FAILS+$(grep -c '^FAIL' <<<"$o")))

ocv() { "$OCV" "$EFI/OC/config.plist" > "$T/ocv.log" 2>&1; local r=$?
        if [ $r = 0 ]; then ok "ocvalidate $OC_VER: $1 ($(grep -m1 -i 'no issues\|completed' "$T/ocv.log" | head -c 80))"
        else bad "ocvalidate $OC_VER: $1 (exit $r)" "$(grep -v '^$' "$T/ocv.log" | tail -25)"; fi; }
ocv "Wi-Fi on"

cp "$EFI/OC/config.plist" "$T/after1.plist"
"$KIT/install-into-efi.sh" "$EFI" > "$T/run2.log" 2>&1 || bad "second run exits 0"
python3 -c "
import plistlib,sys; a=plistlib.load(open(sys.argv[1],'rb')); b=plistlib.load(open(sys.argv[2],'rb')); sys.exit(a!=b)" "$T/after1.plist" "$EFI/OC/config.plist" \
    && ok "a second run changes nothing" || bad "a second run changes nothing" "$(diff <(python3 -c "import plistlib,sys,pprint;pprint.pprint(plistlib.load(open(sys.argv[1],'rb'))['Kernel'])" "$T/after1.plist") <(python3 -c "import plistlib,sys,pprint;pprint.pprint(plistlib.load(open(sys.argv[1],'rb'))['Kernel'])" "$EFI/OC/config.plist") | head -20)"
grep -q "AirPort_RTW89 0.7.1): already set up" "$T/run2.log" && ok "the second run reports the Wi-Fi as already set up" \
    || bad "the second run reports the Wi-Fi as already set up" "$(grep -A8 'Realtek Wi-Fi (' "$T/run2.log")"

echo "== --realtek-wifi no"
"$KIT/install-into-efi.sh" "$EFI" --realtek-wifi no > "$T/run3.log" 2>&1 && ok "--realtek-wifi no exits 0" || bad "--realtek-wifi no exits 0" "$(tail "$T/run3.log")"
o=$(check_cfg off); echo "$o"; N=$((N+$(grep -c '^ok\|^FAIL' <<<"$o"))); FAILS=$((FAILS+$(grep -c '^FAIL' <<<"$o")))
ocv "Wi-Fi off"

echo "== auto with an Intel card"
fake_lspci '04:00.0 Network controller [0280]: Intel Corporation Wi-Fi 6 AX200 [8086:2723]'
rm -rf "$KIT/wifi/kexts"
"$KIT/install-into-efi.sh" "$EFI" > "$T/run4.log" 2>&1 && ok "auto, Intel card: exits 0" || bad "auto, Intel card: exits 0" "$(tail "$T/run4.log")"
! grep -q "Realtek Wi-Fi card found\|downloading" "$T/run4.log" && [ ! -d "$KIT/wifi/kexts" ] \
    && ok "auto, Intel card: nothing Realtek fetched" || bad "auto, Intel card: nothing Realtek fetched"
grep -q "Intel Wi-Fi/Bluetooth kexts: enabled" "$T/run4.log" && ok "auto, Intel card: itlwm enabled instead" || bad "auto, Intel card: itlwm enabled"
ocv "Intel card"

echo "== Realtek Wi-Fi option: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
