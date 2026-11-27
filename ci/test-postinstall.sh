#!/bin/bash
# CI (macOS, sudo): the osxLOQ post-install bundle from postinstall/build-postinstall.sh.
#   sudo -E ci/test-postinstall.sh <repo root> [screenshot dir]
# 1. the app's --wifi-config gives the same config as AirPort_RTW89's own efi/configure.py (Python), on OpenCore 1.0.8's
#    Sample.plist fresh and with the entries switched off; a second run changes nothing; ocvalidate passes
# 2. postinstall.sh on fake volumes (installed system + Data, an older macOS, the stick) and a fake internal ESP with
#    an RTL8852BE on the (fake) PCI bus: --detect, prepare, files and ownership, the internal config, a second run,
#    and what it must refuse (unfinished install, no Data volume, two candidates without --target)
# 3. firstboot.sh: waiting for PhxBringup, giving up after 5 boots, success (disarm + restart), installer failure
# 4. the window opens (GUI session of the runner), screenshot
set -uo pipefail
R=$(cd "${1:-.}" && pwd); SHOTS=${2:-}
B=$R/postinstall/dist/osxLOQ; HELPER="$B/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install"
OC_VER=1.0.8; OC_SHA=2011e8b7216ecb2645d97ea710df965947edd406846e92050b9bc4190be6d27b
T=$(mktemp -d /tmp/postinstall-test.XXXXXX); chmod 755 "$T"; trap 'rm -rf "$T"' EXIT
PB=/usr/libexec/PlistBuddy
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
[ -x "$HELPER" ] || { echo "no app: run postinstall/build-postinstall.sh"; exit 1; }

C=${OC_CACHE:-$T}; Z="$C/OpenCore-$OC_VER-RELEASE.zip"; mkdir -p "$C"
[ -f "$Z" ] || curl -fsSL --retry 3 -o "$Z" "https://github.com/acidanthera/OpenCorePkg/releases/download/$OC_VER/OpenCore-$OC_VER-RELEASE.zip"
[ "$(shasum -a 256 "$Z" | cut -d' ' -f1)" = "$OC_SHA" ] || { echo "OpenCore zip SHA-256 mismatch"; exit 1; }
unzip -qo "$Z" Docs/Sample.plist Utilities/ocvalidate/ocvalidate -d "$T/oc"; OCV="$T/oc/Utilities/ocvalidate/ocvalidate"; chmod +x "$OCV"

# ---------------------------------------------------------------------------------------- 1. Wi-Fi config parity
echo "== 1. --wifi-config vs AirPort_RTW89's configure.py"
PYCFG="$R/opencore-kit/wifi/rtw89_configure.py"
same() {  # a b: same plist content (key order aside)
python3 - "$1" "$2" <<'EOF'
import plistlib, sys
a, b = (plistlib.load(open(p, "rb")) for p in sys.argv[1:3])
if a != b:
    for k in a:
        if a.get(k) != b.get(k): print("differs:", k)
    sys.exit(1)
EOF
}
cp "$T/oc/Docs/Sample.plist" "$T/base.plist"
for variant in fresh switched-off; do
    if [ $variant = switched-off ]; then   # installed then switched off, as the kit's --realtek-wifi no leaves it
        python3 "$PYCFG" install "$T/oc/Docs/Sample.plist" "$T/x.plist" >/dev/null && python3 "$PYCFG" uninstall "$T/x.plist" "$T/base.plist" >/dev/null
    fi
    python3 "$PYCFG" install "$T/base.plist" "$T/py.plist" > "$T/py.out"
    cp "$T/base.plist" "$T/app.plist"; "$HELPER" --wifi-config install "$T/app.plist" > "$T/app.out" 2>&1 || bad "$variant: --wifi-config install exits 0" "$(cat "$T/app.out")"
    o=$(same "$T/py.plist" "$T/app.plist") && ok "$variant: same config as configure.py" || bad "$variant: same config as configure.py" "$o"
    [ "$(grep -c '^  ' "$T/py.out")" = "$(grep -c '^  ' "$T/app.out")" ] && ok "$variant: same number of reported changes ($(grep -c '^  ' "$T/app.out"))" \
        || bad "$variant: reported changes" "py: $(cat "$T/py.out") | app: $(cat "$T/app.out")"
    cp "$T/app.plist" "$T/app2.plist"; o=$("$HELPER" --wifi-config install "$T/app2.plist")
    grep -q "nothing to change" <<<"$o" && same "$T/app.plist" "$T/app2.plist" >/dev/null && ok "$variant: second run changes nothing" || bad "$variant: second run" "$o"
    "$HELPER" --wifi-config check "$T/app.plist" >/dev/null && ok "$variant: --wifi-config check passes after install" || bad "$variant: check after install"
    "$OCV" "$T/app.plist" > "$T/ocv" 2>&1 && ok "$variant: ocvalidate $OC_VER passes" || bad "$variant: ocvalidate" "$(tail -15 "$T/ocv")"
done
"$HELPER" --wifi-config check "$T/oc/Docs/Sample.plist" >/dev/null; [ $? = 3 ] && ok "check on a config without it exits 3" || bad "check exit code without it"
python3 -c "
import plistlib; c=plistlib.load(open('$T/oc/Docs/Sample.plist','rb')); c['Kernel']['Add']=[e for e in c['Kernel']['Add'] if e['BundlePath']!='Lilu.kext']
plistlib.dump(c, open('$T/nolilu.plist','wb'))"
"$HELPER" --wifi-config install "$T/nolilu.plist" >/dev/null 2>&1 && bad "refuses a config without Lilu" || ok "refuses a config without Lilu"

# ---------------------------------------------------------------------------------------- 2. postinstall.sh
echo "== 2. postinstall.sh on fake volumes"
V="$T/Volumes"; HD="$V/Macintosh HD"; DATA="$V/Macintosh HD - Data"; ESP="$T/esp"
mkdir -p "$HD/System/Library/CoreServices" "$DATA/Library" "$V/Sequoia/System/Library/CoreServices" "$V/TAHOE" "$ESP/EFI/OC/Kexts"
sysver() { "$PB" -c "Add :ProductVersion string $2" -c "Add :ProductBuildVersion string $3" "$1/System/Library/CoreServices/SystemVersion.plist" >/dev/null; }
sysver "$HD" 26.6.2 25G100; sysver "$V/Sequoia" 15.7.1 24G231
ditto "$B" "$V/TAHOE/osxLOQ"
S="$V/TAHOE/osxLOQ/postinstall.sh"
: > "$ESP/EFI/OC/OpenCore.efi"
python3 - "$T/oc/Docs/Sample.plist" "$ESP/EFI/OC/config.plist" <<'EOF'
import plistlib, sys
c = plistlib.load(open(sys.argv[1], "rb"))
c["Kernel"]["Add"].append({"Arch": "x86_64", "BundlePath": "PhxBringup.kext", "Comment": "", "Enabled": True,
    "ExecutablePath": "Contents/MacOS/PhxBringup", "MaxKernel": "", "MinKernel": "25.0.0", "PlistPath": "Contents/Info.plist"})
c["Misc"]["Security"]["SecureBootModel"] = "Disabled"
plistlib.dump(c, open(sys.argv[2], "wb"))
EOF
cp -R "$R/opencore-kit/EFI-additions/OC/Kexts/Lilu.kext" "$ESP/EFI/OC/Kexts/" 2>/dev/null; mkdir -p "$ESP/EFI/OC/Kexts/PhxBringup.kext"
cat > "$T/ioreg" <<'EOF'
#!/bin/bash
cat <<'X'
+-o PXSX@0  <class IOPCIDevice, id 0x100000201, registered, matched, active, busy 0 (0 ms), retain 12>
    {
      "vendor-id" = <ec100000>
      "device-id" = <52b80000>
    }
+-o GFX0@0  <class IOPCIDevice, id 0x100000301, registered, matched, active, busy 0 (0 ms), retain 12>
    {
      "vendor-id" = <02100000>
      "device-id" = <bf150000>
    }
X
EOF
chmod 755 "$T/ioreg"
export OSXLOQ_VOLUMES="$V" OSXLOQ_ESP_DIR="$ESP" OSXLOQ_IOREG="$T/ioreg"
d=$(/bin/bash "$S" --detect)
echo "$d" | sed 's/^/      | /'
grep -q '^bundle=yes$' <<<"$d" && ok "detect: the osxLOQ folder is complete (SHA256SUMS)" || bad "detect: bundle" "$(grep ^bundle <<<"$d")"
grep -qF "target=$HD|26.6.2|25G100|$DATA|ready" <<<"$d" && ok "detect: Macintosh HD 26.6.2 ready, Data volume found" || bad "detect: target"
grep -qF "target=$V/Sequoia|15.7.1|24G231||" <<<"$d" && ok "detect: a macOS 15 volume is listed, not ready" || bad "detect: other macOS"
! grep -q "TAHOE" <<<"$(grep ^target <<<"$d")" && ok "detect: the stick itself is not a target" || bad "detect: the stick listed as a target"
grep -q '^card=10ec:b852$' <<<"$d" && ok "detect: RTL8852BE (10ec:b852) from ioreg's little-endian IDs" || bad "detect: card" "$(grep ^card <<<"$d")"
grep -qF "esp=test|$ESP|phxbringup=enabled|wifi=absent|securebootmodel=Disabled" <<<"$d" && ok "detect: internal OpenCore, PhxBringup enabled, Wi-Fi absent" || bad "detect: esp" "$(grep ^esp <<<"$d")"

o=$(/bin/bash "$S" < /dev/null 2>&1); grep -q "nothing changed" <<<"$o" && [ ! -d "$DATA/Library/osxLOQ" ] && ok "without --yes it asks, and a no changes nothing" || bad "asks first" "$o"
/bin/bash "$S" --yes > "$T/prep.log" 2>&1; rc=$?
sed 's/^/      | /' "$T/prep.log"
[ $rc = 0 ] && ok "prepare --yes exits 0" || bad "prepare exits 0 (rc $rc)"
L="$DATA/Library"
[ -f "$L/osxLOQ/payload/install-combined.sh" ] && [ -x "$L/osxLOQ/firstboot.sh" ] && [ "$(cat "$L/osxLOQ/state")" = armed ] \
    && ok "payload, firstboot.sh and state=armed on the Data volume" || bad "staged files"
(cd "$L/osxLOQ/payload" && shasum -a 256 -c MANIFEST.sha256 --quiet) && ok "staged payload matches its MANIFEST (modes and links kept)" || bad "staged payload MANIFEST"
st=$(stat -f '%Su:%Sg %Lp' "$L/LaunchDaemons/com.osxloq.firstboot.plist")
[ "$st" = "root:wheel 644" ] && plutil -lint "$L/LaunchDaemons/com.osxloq.firstboot.plist" >/dev/null && ok "LaunchDaemon root:wheel 644, lints" || bad "LaunchDaemon ownership/mode" "$st"
[ "$(stat -f '%Su' "$L/osxLOQ/payload/install-combined.sh")" = root ] && ok "payload root-owned" || bad "payload ownership"
[ -f "$L/LaunchAgents/com.osxloq.report.plist" ] && ok "login notice agent in place" || bad "login notice agent"
for k in OwlyAirLinkBridge IOSkywalkFamily IO80211FamilyLegacy AirPort_RTW89 AMFIPass; do
    [ -f "$ESP/EFI/OC/Kexts/$k.kext/Contents/MacOS/$k" ] || bad "internal EFI has $k.kext"
done; ok "internal EFI/OC/Kexts has the Wi-Fi kexts"
[ ! -e "$ESP/EFI/OC/Kexts/IO80211FamilyLegacy.kext/Contents/PlugIns/AirPortBrcmNIC.kext" ] && ok "AirPortBrcmNIC not copied" || bad "AirPortBrcmNIC copied"
[ -z "$(find "$ESP" -name '._*')" ] && ok "no AppleDouble files on the ESP" || bad "AppleDouble files on the ESP"
"$HELPER" --wifi-config check "$ESP/EFI/OC/config.plist" >/dev/null && ok "internal config.plist has AirPort_RTW89 set up" || bad "internal config check"
ls "$ESP/EFI/OC/"config.plist.osxloq-* >/dev/null 2>&1 && ok "dated config.plist backup kept" || bad "config backup"
"$OCV" "$ESP/EFI/OC/config.plist" > "$T/ocv" 2>&1 && ok "ocvalidate passes on the internal config" || bad "ocvalidate internal config" "$(tail -10 "$T/ocv")"
o=$(/bin/bash "$S" --yes 2>&1); grep -q "already set up in the internal OpenCore" <<<"$o" && [ "$(ls "$ESP/EFI/OC/"config.plist.osxloq-* | wc -l)" -eq 1 ] \
    && ok "second run: Wi-Fi left alone (no second backup), drivers staged again" || bad "second run" "$o"

mkdir "$DATA/macOS Install Data"; o=$(/bin/bash "$S" --yes 2>&1); rc=$?
[ $rc != 0 ] && grep -q "install not finished" <<<"$o" && ok "refuses an unfinished install (macOS Install Data present)" || bad "unfinished install" "$o"
rmdir "$DATA/macOS Install Data"
mkdir -p "$V/Second/System/Library/CoreServices" "$V/Second - Data/Library"; sysver "$V/Second" 26.6.2 25G100
o=$(/bin/bash "$S" --yes 2>&1); [ $? != 0 ] && grep -q "choose with --target" <<<"$o" && ok "two installs: asks for --target" || bad "two installs" "$o"
o=$(/bin/bash "$S" --yes --target "$V/Second" --wifi no 2>&1) && [ -f "$V/Second - Data/Library/osxLOQ/state" ] && ok "--target picks one" || bad "--target" "$o"
rm -rf "$V/Second" "$V/Second - Data"
mkdir -p "$V/NoData/System/Library/CoreServices"; sysver "$V/NoData" 26.6.2 25G100
o=$(OSXLOQ_NOOWN=1 /bin/bash "$S" --yes --target "$V/NoData" 2>&1); [ $? != 0 ] && grep -q "no Data volume" <<<"$o" && ok "refuses a system without its Data volume" || bad "no Data volume" "$o"
rm -rf "$V/NoData"
unset OSXLOQ_VOLUMES OSXLOQ_ESP_DIR OSXLOQ_IOREG

# ---------------------------------------------------------------------------------------- 3. firstboot.sh
echo "== 3. firstboot.sh"
FB() {  # name phx(yes|no) installer-exit
    local r="$T/fb-$1"; rm -rf "$r"; mkdir -p "$r/Library/LaunchDaemons"
    ditto "$L/osxLOQ" "$r/Library/osxLOQ"; cp "$L/LaunchDaemons/com.osxloq.firstboot.plist" "$r/Library/LaunchDaemons/"
    printf '#!/bin/bash\necho stub installer; touch "%s/installer-ran"; exit %s\n' "$r" "$3" > "$r/Library/osxLOQ/payload/install-combined.sh"
    if [ "$2" = yes ]; then printf '#!/bin/sh\necho \047    "phx-build" = "0.4.0"\047\n' > "$r/ioreg"; else printf '#!/bin/sh\necho nothing\n' > "$r/ioreg"; fi
    chmod 755 "$r/ioreg"; echo "$r"
}
run_fb() { OSXLOQ_ROOT="$1" OSXLOQ_IOREG="$1/ioreg" OSXLOQ_REBOOT="touch $1/rebooted" OSXLOQ_SETTLE=0 /bin/bash "$1/Library/osxLOQ/firstboot.sh"; }
r=$(FB wait no 0); run_fb "$r"
[ "$(sed -n 1p "$r/Library/osxLOQ/result")" = waiting ] && [ -f "$r/Library/LaunchDaemons/com.osxloq.firstboot.plist" ] && [ ! -e "$r/installer-ran" ] \
    && ok "no PhxBringup: waits, stays armed, installer not run" || bad "waiting" "$(cat "$r/var/log/osxloq-firstboot.log")"
for i in 2 3 4 5; do run_fb "$r"; done
[ "$(sed -n 1p "$r/Library/osxLOQ/result")" = failed ] && [ ! -f "$r/Library/LaunchDaemons/com.osxloq.firstboot.plist" ] && [ "$(cat "$r/Library/osxLOQ/state")" = gave-up ] \
    && ok "5 boots without PhxBringup: gives up, removes itself" || bad "gives up after 5" "$(tail -5 "$r/var/log/osxloq-firstboot.log")"
r=$(FB done yes 0); run_fb "$r"
[ "$(sed -n 1p "$r/Library/osxLOQ/result")" = done ] && [ -e "$r/installer-ran" ] && [ -e "$r/rebooted" ] && [ ! -f "$r/Library/LaunchDaemons/com.osxloq.firstboot.plist" ] \
    && ok "PhxBringup running: installs, removes itself, restarts once" || bad "success path" "$(cat "$r/var/log/osxloq-firstboot.log")"
rm -f "$r/rebooted"; run_fb "$r"; [ ! -e "$r/rebooted" ] && ok "after success nothing runs again" || bad "ran again after success"
r=$(FB fail yes 7); run_fb "$r"
[ "$(sed -n 1p "$r/Library/osxLOQ/result")" = failed ] && [ ! -e "$r/rebooted" ] && grep -q "exit 7" "$r/Library/osxLOQ/result" && [ ! -f "$r/Library/LaunchDaemons/com.osxloq.firstboot.plist" ] \
    && ok "installer failure: reported with its exit code, no restart, removed" || bad "failure path" "$(cat "$r/Library/osxLOQ/result")"

# ---------------------------------------------------------------------------------------- 4. the window
echo "== 4. the window"
U=${SUDO_USER:-$(id -un)}
o=$(OSXLOQ_VOLUMES="$V" OSXLOQ_ESP_DIR="$ESP" OSXLOQ_IOREG="$T/ioreg" "$HELPER" --selftest 2>&1)
grep -q "^target=" <<<"$o" && grep -q "^card=10ec:b852" <<<"$o" && ok "--selftest: the app finds postinstall.sh beside it and reads detection" || bad "--selftest" "$o"
sudo -u "$U" env OSXLOQ_VOLUMES="$V" OSXLOQ_ESP_DIR="$ESP" OSXLOQ_IOREG="$T/ioreg" "$HELPER" > "$T/gui.log" 2>&1 & P=$!
sleep 6
if kill -0 $P 2>/dev/null; then ok "the window opens and stays up"; else bad "the window opens" "$(cat "$T/gui.log")"; fi
if [ -n "$SHOTS" ]; then mkdir -p "$SHOTS"; screencapture -x "$SHOTS/osxloq-postinstall.png" 2>/dev/null && ok "screenshot saved" || echo "skip  screenshot (no screen access)"; fi
kill $P 2>/dev/null; wait $P 2>/dev/null

echo "== post-install: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
