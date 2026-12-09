#!/bin/bash
# CI: tools/upstream.py (what .github/workflows/upstream.yml runs), on a scratch copy of the repository, against a local
# stand-in for GitHub (ci/fake-github.py) and PyPI.
#   ci/test-upstream.sh <repo root>
# 1. check: finds what is newer (kexts, nullarc, AirPort_RTW89, the Partition Manager, PyInstaller), changes nothing
# 2. apply --track kit: kexts replaced from RELEASE zips (same bundle only), the fetch scripts' versions and SHA-256s,
#    PyInstaller's pin; osxLOQ Setup's patch version bumped everywhere it is written; release notes written
# 3. apply --track graphics: build-combined.sh's tag, commit, asset name and SHA-256 (the package folder name too)
# 4. a kext zip holding another bundle is refused and nothing changes; a second run finds nothing
set -uo pipefail
R=$(cd "${1:-.}" && pwd)
T=$(mktemp -d); SRV=$T/srv; mkdir -p "$SRV"
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }

python3 "$R/ci/fake-github.py" "$SRV" "$T/port" & SRVPID=$!
trap 'kill $SRVPID 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
API="http://127.0.0.1:$(cat "$T/port")"
export OSXLOQ_GITHUB_API="$API" OSXLOQ_PYPI="$API" OSXLOQ_CACHE_DIR="$T/cache" OSXLOQ_CACHE_TTL=0

# the scratch repository: the files upstream.py reads and writes
W=$T/repo; mkdir -p "$W"
( cd "$R" && tar -cf - tools/upstream.py tools/upstream.json apps/osxloq-setup/updates.py apps/osxloq-setup/osxloq_setup.py \
    apps/osxloq-setup/packaging/README.md apps/build-apps.sh ci/test-apps.sh build-combined.sh \
    opencore-kit/wifi/fetch-realtek-wifi.sh opencore-kit/partmgr/fetch-partmgr.sh opencore-kit/EFI-additions ) | tar -xf - -C "$W"
VER=$(sed -n 's/^VERSION = "\(.*\)"/\1/p' "$W/apps/osxloq-setup/osxloq_setup.py")
NEXT=$(awk -F. '{print $1"."$2"."$3+1}' <<<"$VER")
PYI=$(sed -n 's/^PYINSTALLER=//p' "$W/apps/build-apps.sh")
KD="$W/opencore-kit/EFI-additions/OC/Kexts"
kv() { python3 -c "import plistlib,sys; d=plistlib.load(open(sys.argv[1]+'/Contents/Info.plist','rb')); print(d.get('CFBundleShortVersionString') or d.get('CFBundleVersion'))" "$KD/$1.kext"; }
LILU=$(kv Lilu); VI2C=$(kv VoodooI2C)

PMV=$(sed -n 's/^VERSION=//p' "$W/opencore-kit/partmgr/fetch-partmgr.sh"); PMN=$(awk -F. '{print $1"."$2+1}' <<<"$PMV")
python3 - "$SRV" "$API" "$KD" "$PYI" "$PMN" "$W" <<'EOF'
import hashlib, json, os, plistlib, re, shutil, sys, zipfile
srv, api, kd, pyi, pmn, w = sys.argv[1:]
# the versions in use, from the files themselves (an earlier upstream update may have moved them)
bc = open(os.path.join(w, "build-combined.sh")).read(); fr = open(os.path.join(w, "opencore-kit/wifi/fetch-realtek-wifi.sh")).read()
na_tag = re.search(r"\bNA_TAG=(\S+?);", bc).group(1); nm_tag = re.search(r"\bNM_TAG=(\S+?);", bc).group(1)
na_zip = re.search(r"^NA_ZIP=(\S+)", bc, re.M).group(1)
rtw_tag = re.search(r"AirPort_RTW89/releases/download/(\S+)", fr).group(1); rtw_ver = re.search(r"AirPort_RTW89-(\S+?)\.zip", fr).group(1)
def up(v):      # one minor up: v0.4.0-alpha -> v0.5.0-alpha, 0.7.1 -> 0.8.0
    m = re.match(r"(v?)(\d+)\.(\d+)(?:\.\d+)?(.*)$", v); return f"{m.group(1)}{m.group(2)}.{int(m.group(3)) + 1}.0{m.group(4)}"
na_new, rtw_new, rtw_vnew = up(na_tag), up(rtw_tag), up(rtw_ver)
na_vnew = na_new.lstrip("v")
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def put(path, data):
    p = os.path.join(srv, path); os.makedirs(os.path.dirname(p), exist_ok=True); open(p, "wb").write(data); return p
def kext_zip(path, kexts, ident=None):
    p = os.path.join(srv, path); os.makedirs(os.path.dirname(p), exist_ok=True); tmp = p + ".d"
    for k, ver in kexts:
        d = os.path.join(tmp, k + ".kext"); shutil.copytree(os.path.join(kd, k + ".kext"), d)
        ip = os.path.join(d, "Contents", "Info.plist"); info = plistlib.load(open(ip, "rb"))
        info["CFBundleShortVersionString"] = info["CFBundleVersion"] = ver
        if ident: info["CFBundleIdentifier"] = ident
        plistlib.dump(info, open(ip, "wb"))
    with zipfile.ZipFile(p, "w") as z:
        for root, _, fs in os.walk(tmp):
            for f in fs: z.write(os.path.join(root, f), os.path.relpath(os.path.join(root, f), tmp))
    shutil.rmtree(tmp)
def asset(name, path, digest=True):
    return {"name": name, "browser_download_url": f"{api}/{path}", "digest": f"sha256:{sha(os.path.join(srv, path))}" if digest else None}
def rel(tag, assets, pre=False):
    return {"tag_name": tag, "prerelease": pre, "draft": False, "assets": assets, "html_url": f"https://github.com/x/releases/tag/{tag}"}
def save(path, obj):
    p = os.path.join(srv, path + ".json"); os.makedirs(os.path.dirname(p), exist_ok=True); json.dump(obj, open(p, "w"))
lilu = plistlib.load(open(os.path.join(kd, "Lilu.kext/Contents/Info.plist"), "rb"))["CFBundleShortVersionString"]
a, b, c = (int(x) for x in lilu.split(".")); nl = f"{a}.{b}.{c + 1}"
kext_zip(f"dl/Lilu-{nl}-RELEASE.zip", [("Lilu", nl)]); kext_zip(f"dl/Lilu-{nl}-DEBUG.zip", [("Lilu", nl)], ident="debug.build")
save("repos/acidanthera/Lilu/releases", [rel(nl, [asset(f"Lilu-{nl}-DEBUG.zip", f"dl/Lilu-{nl}-DEBUG.zip"),
                                                  asset(f"Lilu-{nl}-RELEASE.zip", f"dl/Lilu-{nl}-RELEASE.zip")])])
kext_zip("dl/VoodooI2C-9.9.9.zip", [("VoodooI2C", "9.9.9"), ("VoodooI2CHID", "1.0")])
save("repos/VoodooI2C/VoodooI2C/releases", [rel("v9.9.9", [asset("VoodooI2C-9.9.9.zip", "dl/VoodooI2C-9.9.9.zip", digest=False)])])
# every other kext project: its current version (nothing new)
for k, repo in (("VirtualSMC", "acidanthera/VirtualSMC"), ("NVMeFix", "acidanthera/NVMeFix"), ("RestrictEvents", "acidanthera/RestrictEvents"),
                ("BrightnessKeys", "acidanthera/BrightnessKeys"), ("BlueToolFixup", "acidanthera/BrcmPatchRAM"),
                ("VoodooPS2Controller", "acidanthera/VoodooPS2"), ("ECEnabler", "1Revenger1/ECEnabler"),
                ("ForgedInvariant", "ChefKissInc/ForgedInvariant"), ("USBToolBox", "USBToolBox/kext"), ("itlwm", "OpenIntelWireless/itlwm")):
    i = plistlib.load(open(os.path.join(kd, k + ".kext/Contents/Info.plist"), "rb"))
    save(f"repos/{repo}/releases", [rel("v" + (i.get("CFBundleShortVersionString") or i.get("CFBundleVersion")), [])])
# nullarc one step newer (prerelease, no digest), NullMoth unchanged
put(f"dl/nullarc-{na_vnew}.zip", b"nullarc package new"); put(f"dl/PhxBringup.kext-{na_vnew}.zip", b"x")
save("repos/luuumi-dev/nullarc/releases", [rel(na_new, [asset(f"nullarc-{na_vnew}.zip", f"dl/nullarc-{na_vnew}.zip", digest=False),
                                                       asset(f"PhxBringup.kext-{na_vnew}.zip", f"dl/PhxBringup.kext-{na_vnew}.zip")], pre=True)])
save(f"repos/luuumi-dev/nullarc/commits/{na_new}", {"sha": "c" * 40})
save("repos/nullmoth/nvidia-macos-driver/releases", [rel(nm_tag, [])])
# AirPort_RTW89 one step newer with SHA256SUMS; the Partition Manager one minor up; PyInstaller one minor up
put(f"dl/AirPort_RTW89-{rtw_vnew}.zip", b"rtw89 new")
put("dl/SHA256SUMS", f"{sha(os.path.join(srv, f'dl/AirPort_RTW89-{rtw_vnew}.zip'))}  AirPort_RTW89-{rtw_vnew}.zip\n".encode())
save("repos/FranciumOS-org/AirPort_RTW89/releases", [rel(rtw_new, [asset(f"AirPort_RTW89-{rtw_vnew}-tools.zip", f"dl/AirPort_RTW89-{rtw_vnew}.zip", digest=False),  # the real release also ships a tools bundle
     asset(f"AirPort_RTW89-{rtw_vnew}.zip", f"dl/AirPort_RTW89-{rtw_vnew}.zip", digest=False),
     {"name": "SHA256SUMS", "browser_download_url": f"{api}/dl/SHA256SUMS", "digest": None}], pre=True)])
put("dl/PartMgr.efi", f"partmgr {pmn}".encode())
save("repos/Howarddj/opencore-partmgr/releases", [rel(f"v{pmn}", [asset("PartMgr.efi", "dl/PartMgr.efi")])])
x, y, z = (int(v) for v in pyi.split("."))
save("pypi/pyinstaller/json", {"info": {"version": f"{x}.{y + 1}.0"}})
json.dump({"lilu": nl, "pyi": f"{x}.{y + 1}.0", "nullarc_sha": sha(os.path.join(srv, f"dl/nullarc-{na_vnew}.zip")),
           "rtw_sha": sha(os.path.join(srv, f"dl/AirPort_RTW89-{rtw_vnew}.zip")),
           "na_tag": na_tag, "na_new": na_new, "na_vnew": na_vnew, "na_zip": na_zip, "nm_tag": nm_tag,
           "rtw_tag": rtw_tag, "rtw_new": rtw_new, "rtw_ver": rtw_ver, "rtw_vnew": rtw_vnew, "pm_sha": sha(os.path.join(srv, "dl/PartMgr.efi"))},
          open(os.path.join(srv, "expect.json"), "w"))
EOF
X() { python3 -c "import json,sys; print(json.load(open('$SRV/expect.json'))[sys.argv[1]])" "$1"; }
snap() { (cd "$W" && find . -type f ! -name '*.pyc' -exec sha256sum {} + | sort | sha256sum); }

echo "== 1. check"
before=$(snap)
o=$(cd "$W" && python3 tools/upstream.py check 2>&1)
for want in "Lilu.kext: $LILU -> $(X lilu)" "VoodooI2C.kext: $VI2C -> 9.9.9" "VoodooI2CHID.kext: $VI2C -> 9.9.9" \
            "nullarc (Radeon 780M driver): $(X na_tag) -> $(X na_new)" "AirPort_RTW89 (Realtek Wi-Fi): $(X rtw_tag) -> $(X rtw_new)" \
            "Partition Manager: $PMV -> $PMN" "PyInstaller (builds the app): $PYI -> $(X pyi)"; do
    grep -qF "! $want" <<<"$o" || { bad "check misses: $want" "$o"; continue; }
done
grep -q "NullMoth\|VirtualSMC\|ECEnabler" <<<"$o" && bad "check reports something up to date" "$o" || ok "check finds the 7 updates and only those"
[ "$(snap)" = "$before" ] && ok "check changes nothing" || bad "check changed files"

echo "== 2. apply --track kit"
o=$(cd "$W" && python3 tools/upstream.py apply --track kit --notes "$T/notes.md" 2>"$T/kit.log"); rc=$?
v=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d['changed'], d['version'], len(d['items']), sorted({i['track'] for i in d['items']}))" "$o" 2>&1)
[ $rc = 0 ] && [ "$v" = "True $NEXT 6 ['kit']" ] && ok "kit track: 6 updates, version $VER -> $NEXT" || bad "apply kit (rc $rc): $v" "$(cat "$T/kit.log")"
[ "$(kv Lilu)" = "$(X lilu)" ] && [ "$(kv VoodooI2C)" = 9.9.9 ] && [ -d "$KD/VoodooI2C.kext/Contents/PlugIns/VoodooGPIO.kext" ] \
    && grep -q "Lilu-$(X lilu)-RELEASE.zip (SHA-256 matches the release)" "$T/kit.log" \
    && ok "Lilu (RELEASE zip, verified, not the DEBUG one) and VoodooI2C with its plugins replaced" || bad "kexts" "$(cat "$T/kit.log")"
f="$W/opencore-kit/wifi/fetch-realtek-wifi.sh"
grep -qF "releases/download/$(X rtw_new)" "$f" && grep -qF "FILES=\"AirPort_RTW89-$(X rtw_vnew).zip $(X rtw_sha) \$RTW/AirPort_RTW89-$(X rtw_vnew).zip" "$f" \
    && ! grep -qF "$(X rtw_tag)" "$f" && grep -qF "AirPort_RTW89 $(X rtw_vnew), IOSkywalkFamily" "$f" && bash -n "$f" \
    && ok "fetch-realtek-wifi.sh: tag, file name, SHA-256 (from SHA256SUMS) and messages" || bad "realtek" "$(grep -n 'RTW\|0\.[78]' "$f")"
f="$W/opencore-kit/partmgr/fetch-partmgr.sh"
grep -q "^VERSION=$PMN$" "$f" && grep -q "^SHA256=$(X pm_sha)$" "$f" && ok "fetch-partmgr.sh: $PMN and its SHA-256" || bad "partmgr" "$(head -14 "$f")"
grep -q "^PYINSTALLER=$(X pyi)$" "$W/apps/build-apps.sh" && ok "build-apps.sh: PyInstaller $(X pyi)" || bad "pyinstaller"
grep -q "^VERSION = \"$NEXT\"" "$W/apps/osxloq-setup/osxloq_setup.py" && grep -q "VER=$NEXT" "$W/ci/test-apps.sh" \
    && ! grep -q "$VER" "$W/apps/osxloq-setup/packaging/README.md" \
    && ok "osxLOQ Setup $NEXT in the app, its test and the packaging README" || bad "version bump"
grep -q "^- \*\*Lilu.kext\*\* $LILU → $(X lilu)" "$T/notes.md" && grep -qF "AirPort_RTW89 (Realtek Wi-Fi)** $(X rtw_tag) → $(X rtw_new)" "$T/notes.md" \
    && ok "release notes list each update" || bad "notes" "$(cat "$T/notes.md")"
grep -qF "NA_TAG=$(X na_tag);" "$W/build-combined.sh" && ok "the kit track leaves the graphics driver alone" || bad "kit touched graphics"

echo "== 3. apply --track graphics"
o=$(cd "$W" && python3 tools/upstream.py apply --track graphics 2>"$T/gfx.log"); rc=$?
b="$W/build-combined.sh"
[ $rc = 0 ] && grep -qE "NA_TAG=$(X na_new); +NA_COMMIT=c{40}" "$b" && grep -qx "NA_ZIP=nullarc-$(X na_vnew).zip" "$b" \
    && grep -q "^NA_ZIP_SHA=$(X nullarc_sha) " "$b" && grep -qF "R=\"\$NA/nullarc-$(X na_vnew)\"" "$b" && ! grep -qF "$(X na_zip)" "$b" \
    && grep -qF "NM_TAG=$(X nm_tag);" "$b" && bash -n "$b" \
    && ok "build-combined.sh: nullarc $(X na_tag) -> $(X na_new) (tag, commit, package, measured SHA-256, folder); NullMoth unchanged" \
    || bad "graphics (rc $rc)" "$(cat "$T/gfx.log"; grep -n 'NA_\|nullarc-0' "$b")"
grep -q '"version": "'"$(awk -F. '{print $1"."$2"."$3+1}' <<<"$NEXT")"'"' <<<"$o" && ok "a second release bumps the version again" || bad "graphics version" "$o"

echo "== 4. refusals and a quiet run"
o=$(cd "$W" && python3 tools/upstream.py check 2>&1)
grep -q "✓ everything is up to date" <<<"$o" && ok "after applying: everything is up to date" || bad "second check" "$o"
python3 - "$SRV" "$API" "$KD" <<'EOF'
import hashlib, json, os, plistlib, shutil, sys, zipfile
srv, api, kd = sys.argv[1:]
p = os.path.join(srv, "dl/ECEnabler-9.0.0-RELEASE.zip"); tmp = p + ".d"; d = os.path.join(tmp, "ECEnabler.kext")
shutil.copytree(os.path.join(kd, "ECEnabler.kext"), d); ip = os.path.join(d, "Contents/Info.plist"); i = plistlib.load(open(ip, "rb"))
i.update(CFBundleIdentifier="someone.else", CFBundleShortVersionString="9.0.0"); plistlib.dump(i, open(ip, "wb"))
with zipfile.ZipFile(p, "w") as z:
    for root, _, fs in os.walk(tmp):
        for f in fs: z.write(os.path.join(root, f), os.path.relpath(os.path.join(root, f), tmp))
h = hashlib.sha256(open(p, "rb").read()).hexdigest()
json.dump([{"tag_name": "9.0.0", "prerelease": False, "draft": False, "html_url": "x", "assets": [
    {"name": "ECEnabler-9.0.0-RELEASE.zip", "browser_download_url": f"{api}/dl/ECEnabler-9.0.0-RELEASE.zip", "digest": "sha256:" + h}]}],
    open(os.path.join(srv, "repos/1Revenger1/ECEnabler/releases.json"), "w"))
EOF
before=$(snap)
o=$(cd "$W" && python3 tools/upstream.py apply --track kit 2>&1); rc=$?
[ $rc = 1 ] && grep -q "ECEnabler.kext in ECEnabler-9.0.0-RELEASE.zip is someone.else" <<<"$o" && [ "$(snap)" = "$before" ] \
    && ok "a release holding another bundle is refused, and nothing changes (not even the version)" || bad "identifier refusal (rc $rc)" "$o"

echo "== upstream: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
