#!/bin/bash
# CI (no root, no stick): tahoe-kit/stick-update.sh + stick_update.py on a fake built stick (folders) and a fake new build.
#   ci/test-stick-update.sh <repo root>
# The stick has older kexts, an older Partition Manager, the settings of a stick built before the fixes and an older
# post-install folder; the "build" has newer ones. Checks what is reported, what an update changes (and saves first),
# that a second check is clean, and the edge cases: a newer kext on the stick, damaged post-install files, no bundle.
set -uo pipefail
R=$(cd "${1:-.}" && pwd); K="$R/tahoe-kit"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
t()   { if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1" "${3:-}"; fi; }

# ---- fixtures ------------------------------------------------------------------------------------------------
mkkext() {   # mkkext DIR NAME VERSION
    mkdir -p "$1/$2/Contents/MacOS"; printf 'bin %s %s' "$2" "$3" > "$1/$2/Contents/MacOS/${2%.kext}"
    python3 - "$1/$2/Contents/Info.plist" "$3" <<'E'
import plistlib, sys
plistlib.dump({"CFBundleShortVersionString": sys.argv[2], "CFBundleVersion": sys.argv[2]}, open(sys.argv[1], "wb"))
E
}
mkbundle() {   # mkbundle OUT.tar.gz "VERSION TEXT" PAYLOAD
    local w; w=$(mktemp -d); local o="$w/osxLOQ"; mkdir -p "$o/osxLOQ Post-Install.app/Contents/MacOS" "$o/osxLOQ Post-Install.app/Contents/_CodeSignature" "$o/firstboot"
    printf 'app %s' "$3" > "$o/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install"; printf '<plist/>' > "$o/osxLOQ Post-Install.app/Contents/Info.plist"
    printf 'sig' > "$o/osxLOQ Post-Install.app/Contents/_CodeSignature/CodeResources"
    printf '#!/bin/sh\n' > "$o/postinstall.sh"; printf 'payload %s' "$3" > "$o/payload.tar.gz"; printf 'wifi' > "$o/wifi-kexts.tar.gz"; printf 'fb' > "$o/firstboot/firstboot.sh"
    printf 'readme' > "$o/README.txt"; printf '%s\n' "$2" > "$o/VERSION"
    (cd "$o" && find . -type f ! -name SHA256SUMS -printf '%P\n' | sort | while IFS= read -r f; do sha256sum "$f"; done > SHA256SUMS)
    tar -czf "$1" -C "$w" osxLOQ; rm -rf "$w"
}
KIT="$T/kit"
mkkext "$KIT/EFI-additions/OC/Kexts" Lilu.kext 1.7.3; mkkext "$KIT/EFI-additions/OC/Kexts" VirtualSMC.kext 1.3.9
mkkext "$KIT/EFI-additions/OC/Kexts" BrightnessKeys.kext 1.0.4; mkkext "$KIT/wifi/kexts" AirPort_RTW89.kext 0.8.0
mkdir -p "$KIT/partmgr"; printf 'PartMgr 1.7' > "$KIT/partmgr/PartMgr.efi"
mkbundle "$T/new.tar.gz" "osxLOQ post-install 2.8.4" new; mkbundle "$T/old.tar.gz" "osxLOQ post-install 2.8.3" old

mkstick() {   # mkstick DIR: a stick built by an older osxLOQ Setup
    local s=$1; rm -rf "$s"; mkdir -p "$s/oc/EFI/OC/Kexts" "$s/oc/EFI/OC/Tools" "$s/oc/EFI/OC/Drivers" "$s/oc/com.apple.recovery.boot" "$s/tahoe"
    mkkext "$s/oc/EFI/OC/Kexts" Lilu.kext 1.7.2; mkkext "$s/oc/EFI/OC/Kexts" VirtualSMC.kext 1.3.9; mkkext "$s/oc/EFI/OC/Kexts" AirPort_RTW89.kext 0.7.1
    printf 'PartMgr 1.6' > "$s/oc/EFI/OC/Tools/PartMgr.efi"
    printf 'x' > "$s/oc/com.apple.recovery.boot/r.dmg"; printf 'x' > "$s/oc/com.apple.recovery.boot/r.chunklist"; printf 'OPENCORE (dmg)' > "$s/oc/com.apple.recovery.boot/.contentDetails"
    python3 - "$s/oc/EFI/OC/config.plist" <<'E'
import plistlib, sys
add = lambda n, en=True: {"BundlePath": n, "Enabled": en, "ExecutablePath": "Contents/MacOS/" + n[:-5], "PlistPath": "Contents/Info.plist"}
plistlib.dump({"Kernel": {"Add": [add("Lilu.kext"), add("VirtualSMC.kext"), add("AirPort_RTW89.kext"), add("BrightnessKeys.kext")]},
               "Misc": {"Boot": {"HideAuxiliary": True, "LauncherOption": "Full"}, "Security": {"ScanPolicy": 17760515, "DmgLoading": "Disabled"}},
               "NVRAM": {"Add": {"7C436110-AB2A-4BBB-A880-FE41995C9F82": {"boot-args": "keepsyms=1"}}}, "UEFI": {"ConnectDrivers": False, "Drivers": []}},
              open(sys.argv[1], "wb"))
E
    tar -xzf "$T/old.tar.gz" -C "$s/tahoe"
}
S="$T/stick"; mkstick "$S"
printf 'HFS' > "$T/OpenHfsPlus.efi"
A=(--oc "$S/oc/EFI/OC" --tahoe "$S/tahoe" --kit "$KIT" --postinstall "$T/new.tar.gz")
py() { python3 "$K/stick_update.py" "$@"; }

# ---- 1. check ------------------------------------------------------------------------------------------------
o=$(py check "${A[@]}" --json 2>&1); rc=$?
echo "$o" | sed 's/^/      /'
[ $rc = 0 ] && ok "check exits 0 (an update being available is not an error)" || bad "check exit" "rc=$rc"
js=$(grep '^STICKJSON ' <<<"$o" | cut -d' ' -f2-)
st() { python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(next((i['status'] for i in d if i['name']==sys.argv[2]), 'absent'))" "$js" "$1"; }
for c in "Lilu.kext:old" "VirtualSMC.kext:ok" "BrightnessKeys.kext:missing" "AirPort_RTW89.kext:old" "PartMgr.efi:old" \
         "OpenCore settings:old" "Recovery image:ok" "osxLOQ folder:old"; do
    [ "$(st "${c%%:*}")" = "${c##*:}" ] && ok "check: ${c%%:*} is ${c##*:}" || bad "check: ${c%%:*}" "got $(st "${c%%:*}")"
done
py check "${A[@]}" --exit-code >/dev/null 2>&1; [ $? = 1 ] && ok "--exit-code: 1 when something is out of date" || bad "--exit-code"
grep -q "Lilu.kext: 1.7.2 → 1.7.3" <<<"$o" && ok "the report names the versions (1.7.2 → 1.7.3)" || bad "versions in the report"

# ---- 2. update -----------------------------------------------------------------------------------------------
o=$(py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" 2>&1); rc=$?
echo "$o" | sed 's/^/      /'
[ $rc = 0 ] && ok "update exits 0" || bad "update exit" "rc=$rc"
E="$S/oc/EFI/OC"
t "Lilu.kext replaced (1.7.3)" "grep -q 1.7.3 $E/Kexts/Lilu.kext/Contents/Info.plist && grep -q 'Lilu.kext 1.7.3' $E/Kexts/Lilu.kext/Contents/MacOS/Lilu"
t "missing BrightnessKeys.kext copied" "[ -f $E/Kexts/BrightnessKeys.kext/Contents/Info.plist ]"
t "Wi-Fi kext replaced (0.8.0)" "grep -q 0.8.0 $E/Kexts/AirPort_RTW89.kext/Contents/Info.plist"
t "PartMgr.efi replaced" "[ \"\$(cat $E/Tools/PartMgr.efi)\" = 'PartMgr 1.7' ]"
t "post-install folder replaced (2.8.4)" "grep -q 2.8.4 $S/tahoe/osxLOQ/VERSION && grep -qx new <(cut -d' ' -f2 <<<\"\$(sed 's/app //' '$S/tahoe/osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install')\")"
t "config: HideAuxiliary false, LauncherOption Disabled, ScanPolicy 0" "python3 -c \"
import plistlib; c=plistlib.load(open('$E/config.plist','rb')); b=c['Misc']['Boot']
assert b['HideAuxiliary'] is False and b['LauncherOption']=='Disabled' and c['Misc']['Security']['ScanPolicy']==0\""
t "config: HFS+ driver added and listed" "[ -f $E/Drivers/OpenHfsPlus.efi ] && python3 -c \"
import plistlib; c=plistlib.load(open('$E/config.plist','rb')); assert any(isinstance(d,dict) and d['Path']=='OpenHfsPlus.efi' and d['Enabled'] for d in c['UEFI']['Drivers'])\""
t "recovery picker renamed" "[ \"\$(cat $S/oc/com.apple.recovery.boot/.contentDetails)\" = 'macOS Tahoe Recovery' ]"
bk=$(ls "$S/oc/EFI"/osxloq-update-backup-*.tar.gz 2>/dev/null | head -1)
t "backup written next to OC" "[ -f '$bk' ]"
t "backup holds the old Lilu and config.plist" "tar -xzOf '$bk' OC/Kexts/Lilu.kext/Contents/Info.plist | grep -q 1.7.2 && tar -tzf '$bk' | grep -qx OC/config.plist"
t "backup holds the old PartMgr.efi and Wi-Fi kext" "[ \"\$(tar -xzOf '$bk' OC/Tools/PartMgr.efi)\" = 'PartMgr 1.6' ] && tar -tzf '$bk' | grep -q AirPort_RTW89"
o=$(py check "${A[@]}" --exit-code 2>&1); rc=$?
[ $rc = 0 ] && ok "after the update the check is clean" || bad "check after update" "$o"
o=$(py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" 2>&1); grep -q "nothing to update" <<<"$o" && ok "a second update has nothing to do" || bad "second update" "$o"
ls "$S/oc/EFI"/osxloq-update-backup-*.tar.gz | wc -l | grep -qx 1 && ok "no backup made when nothing changed" || bad "extra backup"

# ---- 3. edge cases ---------------------------------------------------------------------------------------------
mkstick "$S"; mkkext "$S/oc/EFI/OC/Kexts" Lilu.kext 9.9.9
o=$(py check "${A[@]}" --json 2>&1); js=$(grep '^STICKJSON ' <<<"$o" | cut -d' ' -f2-)
[ "$(st Lilu.kext)" = newer ] && ok "a newer kext on the stick is reported as newer" || bad "newer kext" "$(st Lilu.kext)"
py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" >/dev/null 2>&1; grep -q 9.9.9 "$S/oc/EFI/OC/Kexts/Lilu.kext/Contents/Info.plist" && ok "…and an update leaves it alone" || bad "newer kext overwritten"

mkstick "$S"; py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" >/dev/null 2>&1
printf 'tampered' > "$S/tahoe/osxLOQ/payload.tar.gz"
o=$(py check "${A[@]}" --json 2>&1); js=$(grep '^STICKJSON ' <<<"$o" | cut -d' ' -f2-)
[ "$(st 'osxLOQ folder')" = bad ] && ok "damaged post-install files are a problem (SHA256SUMS)" || bad "damaged post-install" "$(st 'osxLOQ folder')"
py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" >/dev/null 2>&1; py check "${A[@]}" --exit-code >/dev/null 2>&1 && ok "…and an update puts it right" || bad "repair of damaged post-install"

mkstick "$S"; B=(--oc "$S/oc/EFI/OC" --tahoe "$S/tahoe" --kit "$KIT")
o=$(py check "${B[@]}" --json 2>&1); js=$(grep '^STICKJSON ' <<<"$o" | cut -d' ' -f2-)
[ "$(st 'osxLOQ folder')" = skip ] && ok "no bundle chosen: post-install is not compared" || bad "no bundle" "$(st 'osxLOQ folder')"
py update "${B[@]}" --hfs "$T/OpenHfsPlus.efi" >/dev/null 2>&1; grep -q 2.8.3 "$S/tahoe/osxLOQ/VERSION" && ok "…and an update leaves the post-install folder alone" || bad "post-install touched without a bundle"
mkstick "$S"; rm -rf "$S/tahoe/osxLOQ"
o=$(py check "${A[@]}" --json 2>&1); js=$(grep '^STICKJSON ' <<<"$o" | cut -d' ' -f2-)
[ "$(st 'osxLOQ folder')" = missing ] && ok "no osxLOQ folder on the stick: reported missing (optional)" || bad "missing post-install"
mkstick "$S"; py check --oc "$S/oc/EFI/OC" --kit "$KIT" --postinstall /nonexistent --json 2>&1 | grep -q "not compared\|skip" && ok "TAHOE not mounted: skipped, not an error" || bad "no TAHOE"
mkstick "$S"; for i in 1 2 3 4 5; do mkkext "$S/oc/EFI/OC/Kexts" Lilu.kext 1.0.$i; sleep 1.1; py update "${A[@]}" --hfs "$T/OpenHfsPlus.efi" >/dev/null 2>&1; done
[ "$(ls "$S/oc/EFI"/osxloq-update-backup-*.tar.gz | wc -l)" = 3 ] && ok "only the last three backups are kept" || bad "backup pruning" "$(ls "$S/oc/EFI")"

# ---- 4. the wrapper (folder mode), with the OpenCore release faked for the HFS+ driver ------------------------------
mkstick "$S"
mkdir -p "$T/zip/X64/EFI/OC/Drivers"; printf 'HFS from the release' > "$T/zip/X64/EFI/OC/Drivers/OpenHfsPlus.efi"
(cd "$T/zip" && python3 -c "
import zipfile; z=zipfile.ZipFile('$T/OpenCore-1.0.9-RELEASE.zip','w'); z.write('X64/EFI/OC/Drivers/OpenHfsPlus.efi'); z.close()")
W=(bash "$K/stick-update.sh")
o=$("${W[@]}" check "$S/oc" --tahoe "$S/tahoe" --kit "$KIT" --postinstall "$T/new.tar.gz" 2>&1); rc=$?
[ $rc = 0 ] && grep -q "can be updated" <<<"$o" && ok "stick-update.sh check (folder mode) reports updates" || bad "wrapper check" "$o"
o=$(OC_RELEASE_ZIP="$T/OpenCore-1.0.9-RELEASE.zip" "${W[@]}" update "$S/oc" --tahoe "$S/tahoe" --kit "$KIT" --postinstall "$T/new.tar.gz" 2>&1); rc=$?
echo "$o" | sed 's/^/      /'
[ $rc = 0 ] && grep -q "stick is up to date" <<<"$o" && ok "stick-update.sh update (folder mode) brings the stick up to date" || bad "wrapper update" "rc=$rc"
[ "$(cat "$S/oc/EFI/OC/Drivers/OpenHfsPlus.efi")" = "HFS from the release" ] && ok "the HFS+ driver came from the OpenCore release" || bad "HFS+ driver source"
"${W[@]}" check /nonexistent >/dev/null 2>&1; [ $? != 0 ] && ok "a wrong path fails" || bad "wrong path"

# ---- 4b. a stick given as a device: mounts left read-only by the desktop or a leftover are handled (fake mount tools) ------
FB="$T/fb"; mkdir -p "$FB"; ST="$T/mnt.state"; IMG="$T/devimg"; ULOG="$T/umount.log"
cat > "$FB/id" <<'E'
#!/bin/bash
[ "${1:-}" = -u ] && echo 0 || /usr/bin/id "$@"
E
cat > "$FB/lsblk" <<'E'
#!/bin/bash
case "$*" in *FSTYPE*) echo vfat;; *NAME,LABEL*) echo "/dev/fake1 OPENCORE";; *) exit 1;; esac
E
cat > "$FB/findmnt" <<'E'
#!/bin/bash
# findmnt -nro TARGET -S DEV | findmnt -nro OPTIONS -M MP  (state lines: dev target opts)
case "$*" in
  *"-S "*) awk -v d="${@: -1}" '$1 == d {print $2}' "$FAKE_STATE";;
  *"-M "*) awk -v m="${@: -1}" '$2 == m {print $3; exit}' "$FAKE_STATE";;
esac; exit 0
E
cat > "$FB/mount" <<'E'
#!/bin/bash
case "$*" in *remount*) exit 32;; esac       # cannot remount: the kernel refuses
o=$2; d=$3; mp=$4
cp -a "$FAKE_IMG/." "$mp/"; echo "$d $mp $o" >> "$FAKE_STATE"
E
cat > "$FB/umount" <<'E'
#!/bin/bash
mp=$1; o=$(awk -v m="$mp" '$2 == m {print $3; exit}' "$FAKE_STATE"); [ -n "$o" ] || exit 1
[ "$o" = rw ] && cp -a "$mp/." "$FAKE_IMG/"
grep -v " $mp " "$FAKE_STATE" > "$FAKE_STATE.n"; mv "$FAKE_STATE.n" "$FAKE_STATE"; echo "$mp" >> "$FAKE_ULOG"
E
chmod +x "$FB"/*
export FAKE_STATE="$ST" FAKE_IMG="$IMG" FAKE_ULOG="$ULOG"
mkstick "$S"; rm -rf "$IMG"; cp -a "$S/oc" "$IMG"; rm -rf "$T/leak" "$T/desk"; cp -a "$S/oc" "$T/leak"; cp -a "$S/oc" "$T/desk"
printf '/dev/fake1 %s ro\n/dev/fake1 %s ro\n' "$T/leak" "$T/desk" > "$ST"; : > "$ULOG"
o=$(PATH="$FB:$PATH" bash "$K/stick-update.sh" check /dev/loop0 --kit "$KIT" 2>&1); rc=$?
[ $rc = 0 ] && grep -q "can be updated" <<<"$o" && ok "device check: reads a read-only mount without touching it" || bad "device check" "$o"
[ "$(wc -l < "$ST")" = 2 ] && ok "device check: leaves no mount of its own behind" || bad "check leaked a mount" "$(cat "$ST")"
o=$(OC_RELEASE_ZIP="$T/OpenCore-1.0.9-RELEASE.zip" PATH="$FB:$PATH" bash "$K/stick-update.sh" update /dev/loop0 --kit "$KIT" 2>&1); rc=$?
[ $rc = 0 ] && ok "device update: a stick mounted read-only is remounted writable and updated" || bad "device update" "$o"
[ "$(python3 -c "import plistlib;print(plistlib.load(open('$IMG/EFI/OC/Kexts/Lilu.kext/Contents/Info.plist','rb'))['CFBundleShortVersionString'])")" = 1.7.3 ] && ok "device update: the change reached the stick" || bad "kext not updated on the device"
[ ! -s "$ST" ] && ok "device update: every mount it made is unmounted again (and the old read-only ones are gone)" || bad "mounts left" "$(cat "$ST")"

# ---- 5. the app's "Update built stick" page (Xvfb), driving the same wrapper --------------------------------------
if command -v xvfb-run >/dev/null; then
    mkdir -p "$T/kits" "$T/bin"; ln -s "$KIT" "$T/kits/opencore"; ln -s "$K" "$T/kits/tahoe"
    printf '#!/bin/bash\nexec "$@"\n' > "$T/bin/pkexec"; chmod 755 "$T/bin/pkexec"     # no polkit in CI: "root" is this user
    mkstick "$S"
    cat > "$T/drive.py" <<'EOF'
import os, sys, time
sys.path[:0] = [os.path.join(os.environ["REPO"], "apps", "common"), os.path.join(os.environ["REPO"], "apps", "osxloq-setup")]
import osxloq_setup as m
m.messagebox.askyesno = lambda *a, **k: True          # the confirmation dialog
app = m.App(); app.update()
def pump(secs, until=lambda: False):
    end = time.time() + secs
    while time.time() < end and not until():
        app.update(); time.sleep(0.05)
stick = os.environ["STICK"]
app.show("stickupd")
print("PAGE", "stickupd" in app.pages, "NAV", "stickupd" in app.nav)
app.disks = {stick: dict(path=stick, size=32e9, model="Fake stick", tran="USB", mounts=[stick], reason="")}
app.upd_dev = stick
app.check_stick(root=False); pump(60, lambda: not app.busy and app.upd_items)
rows = {r[2]: r for r in (app.upd_res.item(i, "values") for i in app.upd_res.get_children())}
print("ITEMS", len(app.upd_items), "GO", app.btn_upd_go.instate(["!disabled"]))
print("LILU", rows.get("Lilu.kext"))
print("LOG_HAS_JSON", "STICKJSON" in app.log.get("1.0", "end"))
app.update_stick(); pump(60, lambda: not app.busy and app.upd_items and all(i["status"] in ("ok", "newer", "skip") for i in app.upd_items))
print("AFTER", sorted({i["status"] for i in app.upd_items}), "GO", app.btn_upd_go.instate(["!disabled"]), "MSG", app.upd_msg.cget("text"))
for i in app.tk.call("after", "info"):
    app.after_cancel(i)
app.destroy()
EOF
    o=$(cd "$T" && env -i OSXLOQ_NO_UPDATE_CHECK=1 HOME="$T" PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" REPO="$R" STICK="$S/oc" OSXLOQ_KIT_DIR="$T/kits" \
        OC_RELEASE_ZIP="$T/OpenCore-1.0.9-RELEASE.zip" XDG_CURRENT_DESKTOP=GNOME xvfb-run -a -s "-screen 0 1280x860x24" "${PYTHON:-python3}" "$T/drive.py" 2>&1)
    echo "$o" | sed 's/^/      /' | grep -v "^      $" | tail -12
    grep -q "^PAGE True NAV True" <<<"$o" && ok "app: the Update built stick page and its sidebar entry exist" || bad "app page"
    grep -q "^LILU ('!', 'Kexts', 'Lilu.kext', '1.7.2', '→ 1.7.3'" <<<"$o" && ok "app: Check stick lists Lilu.kext 1.7.2 → 1.7.3 as out of date" || bad "app check table"
    grep -q "^ITEMS [0-9]* GO True" <<<"$o" && ok "app: Update stick is enabled once something is out of date" || bad "app update button"
    grep -q "^LOG_HAS_JSON False" <<<"$o" && ok "app: the machine-readable line is kept out of the log" || bad "STICKJSON in log"
    grep -q "^AFTER \['ok', 'skip'\] GO False MSG ✓ The stick is up to date" <<<"$o" && ok "app: after Update stick everything is up to date" || bad "app update"
    [ "$(python3 -c "import plistlib;print(plistlib.load(open('$S/oc/EFI/OC/Kexts/Lilu.kext/Contents/Info.plist','rb'))['CFBundleShortVersionString'])")" = 1.7.3 ] && ok "app: the kext on the stick is now 1.7.3" || bad "kext after app update"
else
    ok "app page: skipped (no xvfb-run)"
fi

echo "== stick update: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
