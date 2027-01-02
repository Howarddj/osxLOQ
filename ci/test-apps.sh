#!/bin/bash
# CI: smoke-test osxLOQ Setup (apps/build-apps.sh) and the pieces it shares with the kits.
#   ci/test-apps.sh <repo root>       (needs xvfb-run; ImageMagick's import for screenshots, optional)
#  - the zip: unpacks, --version, --check-python with a Steam-style LD_LIBRARY_PATH (the bundled libraries must not
#    reach the programs it starts), the window stays up under Xvfb, the kits it unpacks equal opencore-kit/ and tahoe-kit/
#  - --check-efi: an EFI the OpenCore kit prepared passes; OpenCore's Sample.plist (an EFI that only boots Linux) fails
#  - deps.sh: the package manager and package names for Arch, CachyOS, Debian, Ubuntu, Pop!_OS, Fedora, openSUSE;
#    the copies in opencore-kit/ and tahoe-kit/ are identical
set -uo pipefail
R=$(cd "${1:-.}" && pwd); D=$R/apps/dist; N=osxloq-setup; VER=2.9.3
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAILS=0; NN=0
ok()  { NN=$((NN+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { NN=$((NN+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
mkdir -p "$T/shim" "$D/screens"
printf '#!/bin/sh\necho "child LD_LIBRARY_PATH='"'"'${LD_LIBRARY_PATH:-}'"'"'" >&2\nexec /usr/bin/python3 "$@"\n' > "$T/shim/python3"; chmod 755 "$T/shim/python3"

echo "== $N"
[ -f "$D/$N.zip" ] || { echo "no $D/$N.zip: run apps/build-apps.sh"; exit 1; }
(cd "$T" && unzip -qo "$D/$N.zip") || { echo "zip does not unpack"; exit 1; }
B="$T/$N/$N"
miss=""; for f in "$N" install.sh icon.png README.md "$N.desktop"; do [ -e "$T/$N/$f" ] || miss="$miss $f"; done
[ -z "$miss" ] && ok "zip has the app, install.sh, icon, README, .desktop" || bad "zip lacks:$miss"
IH="$T/home"; mkdir -p "$IH"; HOME="$IH" bash "$T/$N/install.sh" >/dev/null 2>&1
[ -f "$IH/.local/share/icons/hicolor/256x256/apps/$N.png" ] && grep -qx "Icon=$IH/.local/share/icons/hicolor/256x256/apps/$N.png" "$IH/.local/share/applications/$N.desktop" && ok "install.sh: icon installed and the menu entry points at it by full path" || bad "install.sh icon"
v=$("$B" --version 2>&1 | head -1); [ "$v" = "$VER" ] && ok "--version: $v" || bad "--version" "got '$v', want '$VER'"
o=$(PATH="$T/shim:$PATH" LD_LIBRARY_PATH=/opt/steam/runtime/lib "$B" --check-python 2>&1); rc=$?
{ [ $rc = 0 ] && grep -q "python3 OK" <<<"$o" && grep -q "child LD_LIBRARY_PATH=''" <<<"$o"; } \
    && ok "system python3 reads plists and sees no bundled LD_LIBRARY_PATH" || bad "--check-python (exit $rc)" "$o"
X="$T/data"
XDG_DATA_HOME="$X" xvfb-run -a -s "-screen 0 1280x860x24" bash -c "
    '$B' > '$T/app.log' 2>&1 & P=\$!
    sleep 8
    command -v import >/dev/null && import -window root '$D/screens/$N.png' 2>/dev/null
    kill -0 \$P 2>/dev/null && echo alive > '$T/alive'
    kill \$P 2>/dev/null; wait \$P 2>/dev/null; true"
[ -f "$T/alive" ] && ok "window up for 8 s under Xvfb" || bad "window up for 8 s" "$(tail -15 "$T/app.log")"
K="$X/osxloq-setup/kit-$VER"
for pair in "opencore:opencore-kit" "tahoe:tahoe-kit"; do
    sub=${pair%%:*}; repo=${pair#*:}
    diff -rq -x __pycache__ -x cache -x kexts -x out "$R/$repo" "$K/$sub" > "$T/kd" 2>&1 \
        && ok "unpacked kit/$sub = $repo/" || bad "unpacked kit/$sub = $repo/" "$(head -5 "$T/kd")"
done
[ -x "$K/opencore/install-into-efi.sh" ] && [ -x "$K/tahoe/make-tahoe-usb.sh" ] && ok "kit scripts executable" || bad "kit scripts executable"
PM=$(sed -n 's/^SHA256=//p' "$R/opencore-kit/partmgr/fetch-partmgr.sh")
[ -f "$K/opencore/partmgr/PartMgr.efi" ] && [ "$(sha256sum "$K/opencore/partmgr/PartMgr.efi" | cut -d' ' -f1)" = "$PM" ] \
    && ok "PartMgr.efi bundled (pinned release, SHA-256 matches)" || bad "PartMgr.efi bundled" "$(ls -l "$K/opencore/partmgr" 2>&1)"

echo "== --check-efi"
OCZ=${OC_CACHE:-$T}/OpenCore-1.0.8-RELEASE.zip
[ -f "$OCZ" ] || curl -fsSL --retry 3 -o "$OCZ" https://github.com/acidanthera/OpenCorePkg/releases/download/1.0.8/OpenCore-1.0.8-RELEASE.zip
unzip -qo "$OCZ" Docs/Sample.plist -d "$T/oc"
printf 'vendor_id\t: AuthenticAMD\ncpu cores\t: 8\n' > "$T/cpuinfo"
for e in good sample; do mkdir -p "$T/$e/EFI/OC/Kexts" "$T/$e/EFI/OC/ACPI"; : > "$T/$e/EFI/OC/OpenCore.efi"; cp "$T/oc/Docs/Sample.plist" "$T/$e/EFI/OC/config.plist"; done
cp -R "$R"/opencore-kit/EFI-additions/OC/Kexts/* "$T/good/EFI/OC/Kexts/"; : > "$T/good/EFI/OC/ACPI/SSDT-EC.aml"
python3 "$R/opencore-kit/update_config.py" "$T/good/EFI" --cores 8 --realtek-wifi no --intel-wifi no > "$T/uc.log" 2>&1 || bad "update_config.py on the test EFI" "$(tail "$T/uc.log")"
smbios() { python3 -c "import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb')); c['PlatformInfo']['Generic']['SystemProductName']=sys.argv[2]; plistlib.dump(c,open(p,'wb'))" "$@"; }
smbios "$T/good/EFI/OC/config.plist" MacBookPro16,1   # the user's own SMBIOS (GenSMBIOS); Sample.plist has an older model
grep -q "switched on SSDT-EC.aml" "$T/uc.log" && ok "update_config switches on SSDT-EC.aml that Sample.plist lists disabled" || bad "SSDT-EC switched on" "$(grep -i acpi "$T/uc.log")"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" XDG_DATA_HOME="$X" "$B" --check-efi "$T/good/EFI" 2>&1); rc=$?
[ $rc = 0 ] && ! grep -q "^✗" <<<"$o" && ok "--check-efi: the kit-prepared EFI is ready" || bad "--check-efi good (exit $rc)" "$o"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" XDG_DATA_HOME="$X" "$B" --check-efi "$T/sample/EFI" 2>&1); rc=$?
[ $rc = 1 ] && grep -q "no AMD_Vanilla kernel patches" <<<"$o" && grep -q "missing from OC/Kexts" <<<"$o" \
    && ok "--check-efi: an EFI without the AMD patches and kexts is refused" || bad "--check-efi sample (exit $rc)" "$o"
grep -q "SMBIOS iMac19,1: macOS 26 refuses it" <<<"$o" && ok "--check-efi: an SMBIOS macOS 26 refuses (prohibited sign) is reported" \
    || bad "--check-efi unsupported SMBIOS" "$(grep SMBIOS <<<"$o")"
cp -R "$T/good" "$T/oldamd"; python3 -c "
import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb'))
for x in c['Kernel']['Patch']:
    if x.get('MaxKernel') in ('25.99.99', ''): x['MaxKernel'] = '24.99.99'
plistlib.dump(c,open(p,'wb'))" "$T/oldamd/EFI/OC/config.plist"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" python3 "$R/tahoe-kit/check_efi.py" "$T/oldamd/EFI" 2>&1); rc=$?
[ $rc = 1 ] && grep -q "none applies to macOS 26" <<<"$o" && ok "check_efi.py: AMD patches that stop before macOS 26 are refused" || bad "old AMD patches" "$o"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" python3 "$R/tahoe-kit/check_efi.py" "$T/good/EFI" --cores 16 2>&1); rc=$?
[ $rc = 1 ] && grep -q "this CPU has 16" <<<"$o" && ok "check_efi.py: a wrong core count is refused" || bad "core count mismatch" "$o"

echo "== a built stick whose OpenCore lists no macOS (fix-stick.sh, usb_config.py)"
S="$T/stick"; mkdir -p "$S/EFI/OC/Drivers" "$S/com.apple.recovery.boot"
python3 -c "
import plistlib; c=plistlib.load(open('$T/oc/Docs/Sample.plist','rb')); c['Misc']['Boot']['LauncherOption']='Full'
c['UEFI']['Quirks']['RequestBootVarRouting']=True; plistlib.dump(c, open('$S/EFI/OC/config.plist','wb'))"   # as on a system EFI
cp "$S/EFI/OC/config.plist" "$T/stick-orig.plist"
echo d > "$S/com.apple.recovery.boot/BaseSystem.dmg"; echo c > "$S/com.apple.recovery.boot/BaseSystem.chunklist"
o=$(OC_RELEASE_ZIP="$OCZ" DEPS_YES=1 bash "$R/tahoe-kit/fix-stick.sh" "$S" 2>&1); rc=$?
c=$(python3 -c "
import plistlib,sys; c=plistlib.load(open('$S/EFI/OC/config.plist','rb')); d={e['Path']:e['Enabled'] for e in c['UEFI']['Drivers']}
print(c['Misc']['Boot']['HideAuxiliary'], c['Misc']['Security']['ScanPolicy'], d.get('OpenHfsPlus.efi'), d.get('HfsPlus.efi'), c['Misc']['Boot']['LauncherOption'])")
[ $rc = 0 ] && [ "$c" = "False 0 True False Disabled" ] && [ -f "$S/EFI/OC/Drivers/OpenHfsPlus.efi" ] && [ "$(cat "$S/com.apple.recovery.boot/.contentDetails")" = "macOS Tahoe Recovery" ] \
    && ok "fix-stick: recovery shown and named (HideAuxiliary false, ScanPolicy 0, .contentDetails), OpenHfsPlus.efi loaded, LauncherOption Full -> Disabled" || bad "fix-stick (exit $rc): $c" "$o"
unzip -qo "$OCZ" Utilities/ocvalidate/ocvalidate.linux -d "$T/oc"; chmod +x "$T/oc/Utilities/ocvalidate/ocvalidate.linux"
"$T/oc/Utilities/ocvalidate/ocvalidate.linux" "$S/EFI/OC/config.plist" > "$T/ocv" 2>&1 && ok "fix-stick: ocvalidate 1.0.8 passes" || bad "fix-stick: ocvalidate" "$(tail -5 "$T/ocv")"
o=$(OC_RELEASE_ZIP="$OCZ" bash "$R/tahoe-kit/fix-stick.sh" "$S" 2>&1)
! grep -v "Still nothing" <<<"$o" | grep -q "^  [A-Za-z]" && cmp -s "$T/stick-orig.plist" "$S/EFI/OC/config.plist.before-fix" \
    && ok "fix-stick: a second run changes nothing; the backup is the stick's original" || bad "fix-stick second run" "$o"
rm "$S/com.apple.recovery.boot/BaseSystem.dmg"
o=$(OC_RELEASE_ZIP="$OCZ" bash "$R/tahoe-kit/fix-stick.sh" "$S" 2>&1); [ $? != 0 ] && grep -q "no recovery image" <<<"$o" \
    && ok "fix-stick: a stick without the recovery image is reported, not 'fixed'" || bad "fix-stick without recovery" "$o"

echo "== macOS Tahoe fixes (update_config.py --tahoe-fixes)"
TF="$T/tahoe"; cp -R "$T/good" "$TF"; : > "$TF/EFI/OC/ACPI/SSDT-HPET.aml"
python3 -c "
import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb'))
g=c['PlatformInfo']['Generic']; g.update(SystemProductName='MacBookPro16,3', SystemSerialNumber='C02DRSZDP3XY', MLB='M0000000000000001',
    SystemUUID='00000000-0000-0000-0000-000000000000', ROM=bytes(6))
c['Booter']['Quirks'].update(DevirtualiseMmio=True, SetupVirtualMap=True, EnableWriteUnprotector=True)
c['Kernel']['Quirks']['ProvideCurrentCpuInfo']=False; c['UEFI']['APFS']['EnableJumpstart']=False
c['ACPI']['Add'].append({'Comment':'SSDT-HPET','Enabled':True,'Path':'SSDT-HPET.aml'})
c['NVRAM']['Delete']['7C436110-AB2A-4BBB-A880-FE41995C9F82']=[]
plistlib.dump(c,open(p,'wb'))" "$TF/EFI/OC/config.plist"
mkdir -p "$T/net/enp3s0/device" "$T/net/lo"; echo "aa:bb:cc:11:22:33" > "$T/net/enp3s0/address"; echo "00:00:00:00:00:00" > "$T/net/lo/address"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" python3 "$R/tahoe-kit/check_efi.py" "$TF/EFI" 2>&1)
grep -q "DevirtualiseMmio is on" <<<"$o" && grep -q "board serial (MLB) is a placeholder" <<<"$o" \
    && ok "check_efi.py: DevirtualiseMmio (the page fault) and a placeholder board serial are reported" || bad "check_efi Tahoe items" "$o"
h=$(sha256sum "$TF/EFI/OC/config.plist")
UCT() { OC_RELEASE_ZIP="$OCZ" TAHOE_FIXES_NET="$T/net" python3 "$R/opencore-kit/update_config.py" "$1" --cores 8 --realtek-wifi no --intel-wifi no --no-partmgr --tahoe-fixes "${@:2}" 2>&1; }
o=$(UCT "$TF/EFI" --dry-run)
grep -q "SMBIOS: MacBookPro16,3 -> MacBookPro16,1, new serial number and board serial (MacBookPro16,3 does not boot macOS 26)" <<<"$o" \
    && grep -q "DevirtualiseMmio: True -> False" <<<"$o" && [ "$(sha256sum "$TF/EFI/OC/config.plist")" = "$h" ] \
    && ok "--tahoe-fixes --dry-run lists the fixes and writes nothing" || bad "tahoe dry run" "$o"
o=$(UCT "$TF/EFI")
v=$(python3 -c "
import plistlib,sys,re,uuid; c=plistlib.load(open(sys.argv[1],'rb')); g=c['PlatformInfo']['Generic']; q=c['Booter']['Quirks']
print(g['SystemProductName'], bool(re.fullmatch(r'C0[0-9A-Z]{10}', g['SystemSerialNumber'])) and g['SystemSerialNumber']!='C02DRSZDP3XY',
      bool(re.fullmatch(r'[0-9A-Z]{17}', g['MLB'])), uuid.UUID(g['SystemUUID']).int!=0, g['ROM'].hex(),
      q['DevirtualiseMmio'], q['SetupVirtualMap'], q['EnableWriteUnprotector'], c['Kernel']['Quirks']['ProvideCurrentCpuInfo'],
      c['UEFI']['APFS']['EnableJumpstart'], [a['Enabled'] for a in c['ACPI']['Add'] if a['Path']=='SSDT-HPET.aml'][0],
      sorted(c['NVRAM']['Delete']['7C436110-AB2A-4BBB-A880-FE41995C9F82']))" "$TF/EFI/OC/config.plist" 2>&1)
[ "$v" = "MacBookPro16,1 True True True aabbcc112233 False False False True True False ['boot-args', 'csr-active-config']" ] \
    && ok "applied: MacBookPro16,1 with new serials from macserial, SystemUUID, ROM from the network card, quirks, HPET, APFS, NVRAM" \
    || bad "tahoe fixes applied" "$v
$o"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" python3 "$R/tahoe-kit/check_efi.py" "$TF/EFI" 2>&1); rc=$?
[ $rc = 0 ] && ! grep -q "^bad\|placeholder\|DevirtualiseMmio" <<<"$o" && ok "check_efi.py: the fixed EFI is ready" || bad "check after fixes (rc $rc)" "$o"
"$T/oc/Utilities/ocvalidate/ocvalidate.linux" "$TF/EFI/OC/config.plist" > "$T/ocv-tf" 2>&1 && ok "ocvalidate 1.0.8 passes" || bad "ocvalidate after tahoe fixes" "$(tail -5 "$T/ocv-tf")"
s1=$(python3 -c "import plistlib,sys; g=plistlib.load(open(sys.argv[1],'rb'))['PlatformInfo']['Generic']; print(g['SystemSerialNumber'], g['MLB'], g['SystemUUID'])" "$TF/EFI/OC/config.plist")
o=$(UCT "$TF/EFI"); s2=$(python3 -c "import plistlib,sys; g=plistlib.load(open(sys.argv[1],'rb'))['PlatformInfo']['Generic']; print(g['SystemSerialNumber'], g['MLB'], g['SystemUUID'])" "$TF/EFI/OC/config.plist")
grep -q "macOS Tahoe fixes: nothing needed" <<<"$o" && [ "$s1" = "$s2" ] && ok "a second run changes nothing (the new serials stay)" || bad "tahoe second run" "$o"
TK="$T/tahoe-keep"; cp -R "$T/good" "$TK"
python3 -c "
import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb')); g=c['PlatformInfo']['Generic']
g.update(SystemProductName='MacBookPro16,4', SystemSerialNumber='C02ZK0Q1MD6T', MLB='C02016802CDN9PRAA', SystemUUID='0A9B3C51-4E2F-4F2A-9D3B-6E1C7A8B9C0D', ROM=bytes.fromhex('3c22fb112233'))
plistlib.dump(c,open(p,'wb'))" "$TK/EFI/OC/config.plist"
o=$(UCT "$TK/EFI")
k=$(python3 -c "import plistlib,sys; g=plistlib.load(open(sys.argv[1],'rb'))['PlatformInfo']['Generic']; print(g['SystemProductName'], g['SystemSerialNumber'], g['MLB'], g['ROM'].hex())" "$TK/EFI/OC/config.plist")
[ "$k" = "MacBookPro16,4 C02ZK0Q1MD6T C02016802CDN9PRAA 3c22fb112233" ] && ! grep -q "SMBIOS" <<<"$o" \
    && ok "a model Tahoe accepts with real serials is left alone (iCloud uses them)" || bad "keep serials" "$k
$o"

echo "== SSDT-XOSI and the _OSI -> XOSI rename"
X="$T/xosi"; cp -R "$T/good" "$X"; : > "$X/EFI/OC/ACPI/SSDT-XOSI.aml"
python3 -c "
import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb'))
c['ACPI']['Add'].append({'Comment':'SSDT-XOSI','Enabled':True,'Path':'SSDT-XOSI.aml'}); plistlib.dump(c,open(p,'wb'))" "$X/EFI/OC/config.plist"
o=$(CHECK_EFI_CPUINFO="$T/cpuinfo" python3 "$R/tahoe-kit/check_efi.py" "$X/EFI" 2>&1)
grep -q "SSDT-XOSI is enabled without the _OSI -> XOSI rename" <<<"$o" && ok "check_efi.py: SSDT-XOSI without its rename is reported" || bad "XOSI check" "$o"
o=$(python3 "$R/opencore-kit/update_config.py" "$X/EFI" --cores 16 --realtek-wifi no --intel-wifi no 2>&1)
n=$(python3 -c "
import plistlib,sys; c=plistlib.load(open(sys.argv[1],'rb'))
print(sum(1 for p in c['ACPI']['Patch'] if p['Enabled'] and p['Find']==b'_OSI' and p['Replace']==b'XOSI' and p['TableSignature']==b'DSDT'))" "$X/EFI/OC/config.plist")
[ "$n" = 1 ] && grep -q "_OSI -> XOSI on" <<<"$o" && ok "update_config.py adds the rename, limited to the DSDT" || bad "XOSI rename added ($n)" "$o"
python3 "$R/opencore-kit/update_config.py" "$X/EFI" --cores 16 --realtek-wifi no --intel-wifi no >/dev/null 2>&1
n2=$(python3 -c "
import plistlib,sys; c=plistlib.load(open(sys.argv[1],'rb')); print(sum(1 for p in c['ACPI']['Patch'] if p['Find']==b'_OSI'))" "$X/EFI/OC/config.plist")
o=$("$T/oc/Utilities/ocvalidate/ocvalidate.linux" "$X/EFI/OC/config.plist" 2>&1 | tail -1)
[ "$n2" = 1 ] && grep -q "No issues found" <<<"$o" && ok "a second run adds nothing; ocvalidate passes" || bad "XOSI second run ($n2)" "$o"

echo "== the firmware's OpenCore boot option (boot-entry.sh)"
B="$T/be"; mkdir -p "$B/EFI/OC"; : > "$B/EFI/OC/OpenCore.efi"
cat > "$B/ebm" <<'EOS'
#!/bin/bash
S=$STATE; order() { sed -n 's/^order //p' "$S"; }
show() { echo "BootOrder: $(order)"; grep -P '^\d{4}\t' "$S" | while IFS=$'\t' read -r n l p; do printf 'Boot%s* %s\t%s\n' "$n" "$l" "$p"; done; }
case "$1" in
  -v|"") show;;
  --create) shift; while [ $# -gt 0 ]; do case $1 in --part) pt=$2; shift;; --label) l=$2; shift;; --loader) lo=$2; shift;; esac; shift; done
     n=$(printf '%04d' $(( $(grep -cP '^\d{4}\t' "$S") + 3 ))); printf '%s\t%s\tHD(%s,GPT,aaaa-bbbb)/File(%s)\n' "$n" "$l" "$pt" "$lo" >> "$S"
     o=$(order); sed -i '/^order /d' "$S"; echo "order $n${o:+,$o}" >> "$S";;
  --bootorder) sed -i '/^order /d' "$S"; echo "order $2" >> "$S";;
esac
EOS
chmod +x "$B/ebm"
printf 'order 0002,0001\n0001\tLinux Boot Manager\tHD(1,GPT,aaaa-bbbb)/File(\\EFI\\systemd\\systemd-bootx64.efi)\n0002\tOpenCore\tUSB(1,0)/HD(1,GPT,cccc)/File(\\EFI\\OC\\OpenCore.efi)\n' > "$B/state"
be() { STATE="$B/state" EFIBOOTMGR="$B/ebm" BOOT_ENTRY_DEV=/dev/nvme0n1p1 BOOT_ENTRY_PARTUUID=aaaa-bbbb bash "$R/opencore-kit/boot-entry.sh" "$B/EFI" "$@" 2>&1; }
o=$(be --check); [ $? = 2 ] && grep -q "USB(1,0)" <<<"$o" && ok "boot-entry: an OpenCore option left pointing at a removed stick is not taken for yours" || bad "boot-entry --check" "$o"
o=$(be); ord=$(STATE="$B/state" "$B/ebm" | sed -n 's/^BootOrder: //p')
[ "$ord" = "0005,0001" ] && grep -qP '^0005\tOpenCore\tHD\(1,GPT,aaaa-bbbb\)' "$B/state" \
    && ok "boot-entry: OpenCore option re-created on the ESP, in the stale one's place (BootOrder $ord)" || bad "boot-entry create ($ord)" "$o"
o=$(be); n=$(grep -c "OpenCore" "$B/state")
[ $? = 0 ] && grep -q "has an OpenCore boot option" <<<"$o" && [ "$n" = 2 ] && ok "boot-entry: a second run finds it and adds nothing" || bad "boot-entry second run" "$o"

echo "== deps.sh"
cmp -s "$R/opencore-kit/deps.sh" "$R/tahoe-kit/deps.sh" && ok "opencore-kit/deps.sh = tahoe-kit/deps.sh" || bad "the two deps.sh differ"
mkdir -p "$T/pm"; for p in pacman apt-get dnf zypper; do printf '#!/bin/sh\n' > "$T/pm/$p"; chmod 755 "$T/pm/$p"; done
while IFS='|' read -r osr want pkgs; do
    printf '%b\n' "$osr" > "$T/osr"
    pm=$(PATH="$T/pm:/usr/bin:/bin" DEPS_OS_RELEASE="$T/osr" bash "$R/tahoe-kit/deps.sh" --pm)
    got=$(for t in python3 iasl sgdisk pkexec mkfs.exfat; do bash -c ". '$R/tahoe-kit/deps.sh'; deps_pkg $pm $t"; done | tr '\n' ' ')
    [ "$pm" = "$want" ] && [ "$got" = "$pkgs " ] && ok "$(head -1 "$T/osr"): $pm, $pkgs" || bad "$(head -1 "$T/osr")" "got $pm: $got; want $want: $pkgs"
done <<'EOF'
ID=arch|pacman|python acpica gptfdisk polkit exfatprogs
ID=cachyos\nID_LIKE=arch|pacman|python acpica gptfdisk polkit exfatprogs
ID=debian|apt|python3 acpica-tools gdisk pkexec exfatprogs
ID=ubuntu\nID_LIKE=debian|apt|python3 acpica-tools gdisk pkexec exfatprogs
ID=pop\nID_LIKE="ubuntu debian"|apt|python3 acpica-tools gdisk pkexec exfatprogs
ID=fedora|dnf|python3 acpica-tools gdisk polkit exfatprogs
ID="opensuse-tumbleweed"\nID_LIKE="opensuse suse"|zypper|python3 acpica gptfdisk polkit exfatprogs
EOF
o=$(PATH="$T/pm:/usr/bin:/bin" bash "$R/tahoe-kit/deps.sh" --missing python3 no-such-tool-xyz); [ "$o" = "no-such-tool-xyz no-such-tool-xyz" ] \
    && ok "--missing lists only what is not installed" || bad "--missing" "$o"

echo "== apps: $((NN-FAILS))/$NN passed"
[ $FAILS = 0 ]
