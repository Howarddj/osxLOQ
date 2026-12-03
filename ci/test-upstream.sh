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
python3 - "$SRV" "$API" "$KD" "$PYI" "$PMN" <<'EOF'
import hashlib, json, os, plistlib, shutil, sys, zipfile
srv, api, kd, pyi, pmn = sys.argv[1:]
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
# nullarc 0.5.0-alpha (prerelease, no digest), NullMoth unchanged
put("dl/nullarc-0.5.0-alpha.zip", b"nullarc package 0.5.0"); put("dl/PhxBringup.kext-0.5.0-alpha.zip", b"x")
save("repos/luuumi-dev/nullarc/releases", [rel("v0.5.0-alpha", [asset("nullarc-0.5.0-alpha.zip", "dl/nullarc-0.5.0-alpha.zip", digest=False),
                                                                asset("PhxBringup.kext-0.5.0-alpha.zip", "dl/PhxBringup.kext-0.5.0-alpha.zip")], pre=True)])
save("repos/luuumi-dev/nullarc/commits/v0.5.0-alpha", {"sha": "c" * 40})
save("repos/nullmoth/nvidia-macos-driver/releases", [rel("v3.1", [])])
# AirPort_RTW89 0.8.0-BETA with SHA256SUMS; the Partition Manager one minor up; PyInstaller one minor up
put("dl/AirPort_RTW89-0.8.0.zip", b"rtw89 0.8.0")
put("dl/SHA256SUMS", f"{sha(os.path.join(srv, 'dl/AirPort_RTW89-0.8.0.zip'))}  AirPort_RTW89-0.8.0.zip\n".encode())
save("repos/FranciumOS-org/AirPort_RTW89/releases", [rel("v0.8.0-BETA", [asset("AirPort_RTW89-0.8.0.zip", "dl/AirPort_RTW89-0.8.0.zip", digest=False),
     {"name": "SHA256SUMS", "browser_download_url": f"{api}/dl/SHA256SUMS", "digest": None}], pre=True)])
put("dl/PartMgr.efi", f"partmgr {pmn}".encode())
save("repos/Howarddj/opencore-partmgr/releases", [rel(f"v{pmn}", [asset("PartMgr.efi", "dl/PartMgr.efi")])])
x, y, z = (int(v) for v in pyi.split("."))
save("pypi/pyinstaller/json", {"info": {"version": f"{x}.{y + 1}.0"}})
json.dump({"lilu": nl, "pyi": f"{x}.{y + 1}.0", "nullarc_sha": sha(os.path.join(srv, "dl/nullarc-0.5.0-alpha.zip")),
           "rtw_sha": sha(os.path.join(srv, "dl/AirPort_RTW89-0.8.0.zip")), "pm_sha": sha(os.path.join(srv, "dl/PartMgr.efi"))},
          open(os.path.join(srv, "expect.json"), "w"))
EOF
X() { python3 -c "import json,sys; print(json.load(open('$SRV/expect.json'))[sys.argv[1]])" "$1"; }
snap() { (cd "$W" && find . -type f ! -name '*.pyc' -exec sha256sum {} + | sort | sha256sum); }

echo "== 1. check"
before=$(snap)
o=$(cd "$W" && python3 tools/upstream.py check 2>&1)
for want in "Lilu.kext: $LILU -> $(X lilu)" "VoodooI2C.kext: $VI2C -> 9.9.9" "VoodooI2CHID.kext: $VI2C -> 9.9.9" \
            "nullarc (Radeon 780M driver): v0.4.0-alpha -> v0.5.0-alpha" "AirPort_RTW89 (Realtek Wi-Fi): v0.7.1-BETA -> v0.8.0-BETA" \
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
grep -q "releases/download/v0.8.0-BETA$" "$f" && grep -q "^FILES=\"AirPort_RTW89-0.8.0.zip $(X rtw_sha) \$RTW/AirPort_RTW89-0.8.0.zip" "$f" \
    && ! grep -q "0\.7\.1" "$f" && grep -q 'AirPort_RTW89 0.8.0, IOSkywalkFamily' "$f" && bash -n "$f" \
    && ok "fetch-realtek-wifi.sh: tag, file name, SHA-256 (from SHA256SUMS) and messages" || bad "realtek" "$(grep -n 'RTW\|0\.[78]' "$f")"
f="$W/opencore-kit/partmgr/fetch-partmgr.sh"
grep -q "^VERSION=$PMN$" "$f" && grep -q "^SHA256=$(X pm_sha)$" "$f" && ok "fetch-partmgr.sh: $PMN and its SHA-256" || bad "partmgr" "$(head -14 "$f")"
grep -q "^PYINSTALLER=$(X pyi)$" "$W/apps/build-apps.sh" && ok "build-apps.sh: PyInstaller $(X pyi)" || bad "pyinstaller"
grep -q "^VERSION = \"$NEXT\"" "$W/apps/osxloq-setup/osxloq_setup.py" && grep -q "VER=$NEXT" "$W/ci/test-apps.sh" \
    && ! grep -q "$VER" "$W/apps/osxloq-setup/packaging/README.md" \
    && ok "osxLOQ Setup $NEXT in the app, its test and the packaging README" || bad "version bump"
grep -q "^- \*\*Lilu.kext\*\* $LILU → $(X lilu)" "$T/notes.md" && grep -q "AirPort_RTW89 (Realtek Wi-Fi)\*\* v0.7.1-BETA → v0.8.0-BETA" "$T/notes.md" \
    && ok "release notes list each update" || bad "notes" "$(cat "$T/notes.md")"
grep -q "NA_TAG=v0.4.0-alpha" "$W/build-combined.sh" && ok "the kit track leaves the graphics driver alone" || bad "kit touched graphics"

echo "== 3. apply --track graphics"
o=$(cd "$W" && python3 tools/upstream.py apply --track graphics 2>"$T/gfx.log"); rc=$?
b="$W/build-combined.sh"
[ $rc = 0 ] && grep -q "NA_TAG=v0.5.0-alpha;  NA_COMMIT=cccccccccccccccccccccccccccccccccccccccc" "$b" && grep -q "^NA_ZIP=nullarc-0.5.0-alpha.zip$" "$b" \
    && grep -q "^NA_ZIP_SHA=$(X nullarc_sha) " "$b" && grep -q 'R="$NA/nullarc-0.5.0-alpha"' "$b" && ! grep -q "nullarc-0.4.0-alpha.zip" "$b" \
    && grep -q "NM_TAG=v3.1; " "$b" && bash -n "$b" \
    && ok "build-combined.sh: nullarc v0.5.0-alpha (tag, commit, package, measured SHA-256, folder); NullMoth unchanged" \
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
