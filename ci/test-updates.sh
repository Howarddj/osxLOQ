#!/bin/bash
# CI: osxLOQ Setup's updates (apps/osxloq-setup/updates.py, opencore-kit/update-kexts.sh, the Updates page), against
# a local stand-in for GitHub (ci/fake-github.py).
#   ci/test-updates.sh <repo root> [python with tkinter]        (needs apps/dist/osxloq-setup.zip: apps/build-apps.sh)
# 1. the app: the newest apps-v* release (not drafts, prereleases or other tags), its zip checked against the asset
#    digest or SHA256SUMS (a mismatch or no hash at all is refused), installed with its install.sh
# 2. kexts: each kext in an EFI against its project's newest release; RELEASE zips over DEBUG; a different bundle is
#    refused; update-kexts.sh replaces with a backup, and puts the backup back when the EFI check finds a new problem
# 3. pinned components: new releases and commits since the pinned ones; OpenCore's version from NVRAM; the pins in
#    opencore-kit/updates.json match build-combined.sh and the fetch scripts
# 4. the window: the startup check offers the update (once per version when skipped), the Updates page fills its tables
set -uo pipefail
R=$(cd "${1:-.}" && pwd); PY=${2:-python3}
T=$(mktemp -d); chmod 755 "$T"; SRV=$T/srv; mkdir -p "$SRV"
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
ZIP="$R/apps/dist/osxloq-setup.zip"; [ -f "$ZIP" ] || { echo "build the apps first (apps/build-apps.sh)"; exit 1; }
VER=$(python3 -c "import re;print(re.search(r'VERSION = \"([^\"]+)\"', open('$R/apps/osxloq-setup/osxloq_setup.py').read()).group(1))")

python3 "$R/ci/fake-github.py" "$SRV" "$T/port" & SRVPID=$!
trap 'kill $SRVPID 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
API="http://127.0.0.1:$(cat "$T/port")"; export OSXLOQ_GITHUB_API="$API"
export OSXLOQ_CACHE_DIR="$T/cache" OSXLOQ_CACHE_TTL=0     # every check asks the server (with the ETag)
export PYTHONPATH="$R/apps/osxloq-setup:$R/apps/common"
U() { "$PY" -c "import sys, updates as u; $1" "${@:2}"; }

python3 - "$SRV" "$API" "$ZIP" "$VER" <<'EOF'
import hashlib, json, os, sys, shutil
srv, api, zp, ver = sys.argv[1:]
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def put(path, src):
    d = os.path.join(srv, path); os.makedirs(os.path.dirname(d), exist_ok=True); shutil.copy(src, d); return d
def asset(name, path, digest=True):
    return {"name": name, "browser_download_url": f"{api}/{path}", "digest": f"sha256:{sha(os.path.join(srv, path))}" if digest else None}
def rel(tag, assets=(), pre=False, draft=False, body=""):
    return {"tag_name": tag, "prerelease": pre, "draft": draft, "assets": list(assets), "body": body,
            "html_url": f"https://github.com/x/releases/tag/{tag}", "published_at": "2026-12-01T10:00:00Z"}
def save(path, obj):
    p = os.path.join(srv, path + ".json"); os.makedirs(os.path.dirname(p), exist_ok=True); json.dump(obj, open(p, "w"))
maj, mi, pa = (int(x) for x in ver.split("."))
newv = f"{maj}.{mi + 1}.0"
put(f"dl/app/{newv}/osxloq-setup.zip", zp)
put(f"dl/app/bad/osxloq-setup.zip", zp)
open(os.path.join(srv, "dl/app/bad/osxloq-setup.zip"), "ab").write(b"tampered")
good = asset("osxloq-setup.zip", f"dl/app/{newv}/osxloq-setup.zip")
save("repos/Howarddj/osxLOQ/releases", [
    rel(f"apps-v{maj + 5}.0.0", [good], pre=True), rel(f"apps-v{maj + 6}.0.0", [good], draft=True),
    rel("v99.0", [good]), rel(f"apps-v{newv}", [good], body="## What's new\n- an update check\n- kext updates"),
    rel(f"apps-v{ver}", [good])])
# the same release three ways, for the hash rules
bad = dict(asset("osxloq-setup.zip", "dl/app/bad/osxloq-setup.zip", digest=False)); bad["digest"] = good["digest"]
nohash = asset("osxloq-setup.zip", f"dl/app/{newv}/osxloq-setup.zip", digest=False)
open(os.path.join(srv, "dl/app/SHA256SUMS"), "w").write(f"{good['digest'][7:]}  osxloq-setup.zip\n")
sums = {"name": "SHA256SUMS", "browser_download_url": f"{api}/dl/app/SHA256SUMS", "digest": None}
json.dump({"tampered": rel(f"apps-v{newv}", [bad]), "sums": rel(f"apps-v{newv}", [nohash, sums]),
           "nohash": rel(f"apps-v{newv}", [nohash])}, open(os.path.join(srv, "cases.json"), "w"))
EOF

echo "== 1. the app"
# the kit as the app sees it: kit/opencore, kit/tahoe
mkdir -p "$T/kits"; ln -s "$R/opencore-kit" "$T/kits/opencore"; ln -s "$R/tahoe-kit" "$T/kits/tahoe"
o=$(U 'c=u.load_catalog(sys.argv[1]); a=u.check_app(sys.argv[2], c); print(a["latest"], a["newer"], a["asset"]["name"])' "$T/kits" "$VER" 2>&1)
NEWV=$(cut -d' ' -f1 <<<"$o")
[ "$(cut -d' ' -f2- <<<"$o")" = "True osxloq-setup.zip" ] && [ "$NEWV" != "$VER" ] \
    && ok "newest apps-v release found ($NEWV): drafts, prereleases and other tags ignored" || bad "check_app" "$o"
o=$(U 'c=u.load_catalog(sys.argv[1]); a=u.check_app(sys.argv[2], c); print(a["newer"])' "$T/kits" "$NEWV" 2>&1)
[ "$o" = False ] && ok "the newest version itself: no update offered" || bad "check_app at the newest" "$o"
o=$(U 'print(u.newer("2.10.0","2.9.9"), u.newer("0.5.0-alpha","v0.4.0-alpha"), u.newer("1.0.0","1.0.0-beta"), u.newer("1.0","1.0.0"), u.same_version("v2.9.1","2.9.1"), u.newer("1.7.2","1.7.10"))')
[ "$o" = "True True True False True False" ] && ok "version order (2.10 > 2.9.9, release > prerelease, 1.0 = 1.0.0, v-prefix)" || bad "version order" "$o"
HOMEX="$T/home"; mkdir -p "$HOMEX"
o=$(HOME="$HOMEX" U '
import tempfile, subprocess, os
c=u.load_catalog(sys.argv[1]); a=u.check_app(sys.argv[2], c); w=tempfile.mkdtemp()
d=u.fetch_app(a, w); print("DIR", os.path.isfile(os.path.join(d, "install.sh")), os.access(os.path.join(d, "osxloq-setup"), os.X_OK))
subprocess.run(["bash", os.path.join(d, "install.sh")], check=True, stdout=subprocess.DEVNULL)' "$T/kits" "$VER" 2>&1)
grep -q "DIR True True" <<<"$o" && ok "the app zip downloaded, SHA-256 checked against the digest, unpacked (binary executable)" || bad "fetch_app" "$o"
o=$(HOME="$HOMEX" "$HOMEX/.local/bin/osxloq-setup" --version 2>&1)
[ "$o" = "$VER" ] && [ -f "$HOMEX/.local/share/applications/osxloq-setup.desktop" ] \
    && ok "its install.sh installed it for the user (~/.local/bin/osxloq-setup --version: $o)" || bad "install.sh" "$o"
for case in tampered sums nohash; do
    o=$(U '
import json, tempfile
r=json.load(open(sys.argv[1]))[sys.argv[2]]; a={"latest":"x","release":r,"asset":r["assets"][0]}
try: u.fetch_app(a, tempfile.mkdtemp()); print("INSTALLED")
except u.UpdateError as e: print("REFUSED", e)' "$SRV/cases.json" "$case" 2>&1)
    case $case in
        tampered) grep -q "^REFUSED .*does not match" <<<"$o" && ok "a download that does not match the digest is refused" || bad "tampered" "$o";;
        sums)     grep -q "^INSTALLED" <<<"$o" && ok "no digest: the release's SHA256SUMS is used" || bad "SHA256SUMS" "$o";;
        nohash)   grep -q "^REFUSED .*no SHA-256" <<<"$o" && ok "no published hash at all: the app is not installed" || bad "no hash" "$o";;
    esac
done

echo "== 2. kexts"
OCZ=${OC_CACHE:-$T}/OpenCore-1.0.8-RELEASE.zip
[ -f "$OCZ" ] || curl -fsSL --retry 3 -o "$OCZ" https://github.com/acidanthera/OpenCorePkg/releases/download/1.0.8/OpenCore-1.0.8-RELEASE.zip
E="$T/esp/EFI"; mkdir -p "$E/OC/Kexts" "$E/OC/ACPI" "$E/BOOT"
unzip -p "$OCZ" Docs/Sample.plist > "$E/OC/config.plist"; : > "$E/OC/OpenCore.efi"; : > "$E/OC/ACPI/SSDT-EC.aml"
cp -R "$R"/opencore-kit/EFI-additions/OC/Kexts/* "$E/OC/Kexts/"
mkdir -p "$E/OC/Kexts/Mystery.kext/Contents"; printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>x.mystery</string><key>CFBundleShortVersionString</key><string>1.0</string></dict></plist>' > "$E/OC/Kexts/Mystery.kext/Contents/Info.plist"
python3 "$R/opencore-kit/update_config.py" "$E" --cores 8 --realtek-wifi no --intel-wifi no >/dev/null 2>&1 || bad "prepare the EFI"
python3 -c "import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb')); c['PlatformInfo']['Generic']['SystemProductName']='MacBookPro16,1'; plistlib.dump(c,open(p,'wb'))" "$E/OC/config.plist"
printf 'vendor_id\t: AuthenticAMD\ncpu cores\t: 8\n' > "$T/cpuinfo"; export CHECK_EFI_CPUINFO="$T/cpuinfo"
python3 - "$SRV" "$API" "$E/OC/Kexts" <<'EOF'
import hashlib, json, os, plistlib, shutil, sys, zipfile
srv, api, kd = sys.argv[1:]
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def kext_zip(path, kexts, edit=None, drop=()):
    p = os.path.join(srv, path); os.makedirs(os.path.dirname(p), exist_ok=True)
    tmp = p + ".d"; shutil.rmtree(tmp, ignore_errors=True)
    for k, ver in kexts:
        dst = os.path.join(tmp, "Kexts" if "VirtualSMC" in path else "", k + ".kext"); shutil.copytree(os.path.join(kd, k + ".kext"), dst)
        ip = os.path.join(dst, "Contents", "Info.plist"); d = plistlib.load(open(ip, "rb"))
        d["CFBundleShortVersionString"] = ver; d["CFBundleVersion"] = ver
        if edit: d.update(edit)
        plistlib.dump(d, open(ip, "wb"))
        for x in drop:
            shutil.rmtree(os.path.join(dst, x), ignore_errors=True)
    with zipfile.ZipFile(p, "w") as z:
        for root, _, fs in os.walk(tmp):
            for f in fs:
                z.write(os.path.join(root, f), os.path.relpath(os.path.join(root, f), tmp))
    shutil.rmtree(tmp); return p
def asset(name, path, digest=True):
    return {"name": name, "browser_download_url": f"{api}/{path}", "digest": f"sha256:{sha(os.path.join(srv, path))}" if digest else None}
def rel(tag, assets, pre=False):
    return {"tag_name": tag, "prerelease": pre, "draft": False, "assets": assets, "html_url": f"https://github.com/r/releases/tag/{tag}",
            "published_at": "2026-12-01T00:00:00Z"}
def save(repo, rels):
    p = os.path.join(srv, "repos", repo, "releases.json"); os.makedirs(os.path.dirname(p), exist_ok=True); json.dump(rels, open(p, "w"))
# Lilu 1.7.3: RELEASE (digest) and DEBUG; the DEBUG zip carries a different identifier, so picking it would fail
kext_zip("dl/lilu/Lilu-1.7.3-RELEASE.zip", [("Lilu", "1.7.3")])
kext_zip("dl/lilu/Lilu-1.7.3-DEBUG.zip", [("Lilu", "1.7.3")], edit={"CFBundleIdentifier": "debug.only"})
save("acidanthera/Lilu", [rel("1.7.3", [asset("Lilu-1.7.3-DEBUG.zip", "dl/lilu/Lilu-1.7.3-DEBUG.zip"),
                                        asset("Lilu-1.7.3-RELEASE.zip", "dl/lilu/Lilu-1.7.3-RELEASE.zip")]),
                          rel("1.7.2", [])])
# VoodooI2C 2.9.2 without the VoodooGPIO plugin the config enables: the EFI check finds it, the update is undone
kext_zip("dl/vi2c/VoodooI2C-2.9.2.zip", [("VoodooI2C", "2.9.2"), ("VoodooI2CHID", "1.0")], drop=("Contents/PlugIns/VoodooGPIO.kext",))
save("VoodooI2C/VoodooI2C", [rel("v2.9.2", [asset("VoodooI2C-2.9.2.zip", "dl/vi2c/VoodooI2C-2.9.2.zip", digest=False)])])
# RestrictEvents: the latest release is older than the EFI's; NVMeFix: the same; ECEnabler: a zip of another bundle
save("acidanthera/RestrictEvents", [rel("1.1.5", [])])
save("acidanthera/NVMeFix", [rel("1.1.3", [])])
kext_zip("dl/ece/ECEnabler-1.0.7-RELEASE.zip", [("ECEnabler", "1.0.7")], edit={"CFBundleIdentifier": "someone.else"})
save("1Revenger1/ECEnabler", [rel("1.0.7", [asset("ECEnabler-1.0.7-RELEASE.zip", "dl/ece/ECEnabler-1.0.7-RELEASE.zip")])])
# VirtualSMC 1.3.9: VirtualSMC and SMCBatteryManager in one zip, under Kexts/
kext_zip("dl/vsmc/VirtualSMC-1.3.9-RELEASE.zip", [("VirtualSMC", "1.3.9"), ("SMCBatteryManager", "1.3.9")])
save("acidanthera/VirtualSMC", [rel("1.3.9", [asset("VirtualSMC-1.3.9-RELEASE.zip", "dl/vsmc/VirtualSMC-1.3.9-RELEASE.zip")])])
EOF
o=$(U '
import json
rows=u.check_kexts(sys.argv[1], u.load_catalog(sys.argv[2]))
for r in rows: print(r["kext"], "|", r["yours"], "|", r["latest"], "|", r["status"])' "$E" "$T/kits" 2>&1)
st() { grep "^$1 |" <<<"$o" | awk -F' [|] ' '{print $NF}'; }
[ "$(st Lilu)" = update ] && [ "$(st VoodooI2C)" = update ] && [ "$(st VoodooI2CHID)" = update ] \
    && ok "Lilu 1.7.2 -> 1.7.3, VoodooI2C 2.9.1 -> 2.9.2, VoodooI2CHID (its package's version) reported" || bad "check_kexts updates" "$o"
[ "$(st RestrictEvents)" = newer ] && [ "$(st NVMeFix)" = "up to date" ] && [ "$(st AMFIPass)" = managed ] \
    && [ "$(st PhxBringup)" = managed ] && [ "$(st Mystery)" = "not tracked" ] && [ "$(st BrightnessKeys)" = error ] \
    && ok "newer than the release, up to date, osxLOQ-managed (PhxBringup, AMFIPass), untracked, and a missing project reported apart" \
    || bad "check_kexts statuses" "$o"
grep -c " | " <<<"$o" | grep -qx "$(ls -d "$E"/OC/Kexts/*.kext | wc -l)" && ok "one row per kext in the EFI" || bad "row count" "$o"
STG=$T/stage; mkdir -p "$STG"
o=$(U '
rows=[r for r in u.check_kexts(sys.argv[1], u.load_catalog(sys.argv[2])) if r["kext"] in ("Lilu","VirtualSMC","SMCBatteryManager")]
print(u.fetch_kexts(rows, sys.argv[3], log=print))' "$E" "$T/kits" "$STG" 2>&1)
v=$(python3 -c "import plistlib; print(plistlib.load(open('$STG/Lilu.kext/Contents/Info.plist','rb'))['CFBundleIdentifier'])" 2>&1)
grep -q "Lilu-1.7.3-RELEASE.zip: SHA-256 matches the digest" <<<"$o" && [ "$v" = as.vit9696.Lilu ] && [ -d "$STG/SMCBatteryManager.kext" ] \
    && [ "$(grep -c 'VirtualSMC-1.3.9' "$SRV/requests.log")" = 1 ] \
    && ok "RELEASE zip (not DEBUG) downloaded and verified; two kexts from one zip fetched once" || bad "fetch_kexts" "$o"
o=$(U '
rows=[r for r in u.check_kexts(sys.argv[1], u.load_catalog(sys.argv[2])) if r["kext"]=="ECEnabler"]
try: u.fetch_kexts(rows, sys.argv[3]); print("STAGED")
except u.UpdateError as e: print("REFUSED", e)' "$E" "$T/kits" "$T/stage-ece" 2>&1)
grep -q "^REFUSED .*someone.else.*not replacing" <<<"$o" && ok "a zip holding a different bundle (CFBundleIdentifier) is refused" || bad "identifier check" "$o"

before=$(cd "$T/esp" && find . -type f -exec sha256sum {} + | sort | sha256sum)
o=$(bash "$R/opencore-kit/update-kexts.sh" "$E" "$STG" "$R/tahoe-kit/check_efi.py" 2>&1); rc=$?
nv=$(python3 -c "import plistlib; print(plistlib.load(open('$E/OC/Kexts/Lilu.kext/Contents/Info.plist','rb'))['CFBundleShortVersionString'])")
BK=$(sed -n 's/^✓ backup: //p' <<<"$o")
[ $rc = 0 ] && [ "$nv" = 1.7.3 ] && grep -q "Lilu 1.7.2 -> 1.7.3" <<<"$o" && grep -q "nothing new is wrong" <<<"$o" && [ -f "$BK" ] \
    && ok "update-kexts.sh: Lilu, VirtualSMC, SMCBatteryManager replaced after a backup ($(basename "$BK")); EFI check clean" \
    || bad "update-kexts.sh (rc $rc)" "$o"
tar -tzf "$BK" > "$T/bk.list" 2>/dev/null; grep -q "^EFI/OC/Kexts/Lilu.kext/" "$T/bk.list" && ok "the backup is the whole EFI folder (the Restore page's format)" || bad "backup format"
rm -f "$BK"
mid=$(cd "$T/esp" && find . -type f -exec sha256sum {} + | sort | sha256sum)
STG2=$T/stage2; mkdir -p "$STG2"
U 'rows=[r for r in u.check_kexts(sys.argv[1], u.load_catalog(sys.argv[2])) if r["kext"] in ("VoodooI2C","VoodooI2CHID")]
u.fetch_kexts(rows, sys.argv[3])' "$E" "$T/kits" "$STG2" >/dev/null 2>&1
o=$(bash "$R/opencore-kit/update-kexts.sh" "$E" "$STG2" "$R/tahoe-kit/check_efi.py" 2>&1); rc=$?
BK=$(sed -n 's/^✓ backup: //p' <<<"$o"); rm -f "$BK"
[ $rc = 1 ] && grep -q "VoodooGPIO" <<<"$o" && grep -q "put the backup back" <<<"$o" \
    && [ "$(cd "$T/esp" && find . -type f -exec sha256sum {} + | sort | sha256sum)" = "$mid" ] \
    && ok "VoodooI2C without a plugin the config enables: the EFI check catches it and the EFI is put back exactly" \
    || bad "update-kexts.sh revert (rc $rc)" "$o"
mkdir -p "$T/stage3/NotThere.kext/Contents"; cp "$E/OC/Kexts/Lilu.kext/Contents/Info.plist" "$T/stage3/NotThere.kext/Contents/"
o=$(bash "$R/opencore-kit/update-kexts.sh" "$E" "$T/stage3" 2>&1); rc=$?
[ $rc = 1 ] && grep -q "only kexts already in the EFI" <<<"$o" && ok "a kext the EFI does not have is not added" || bad "unknown kext" "$o"

echo "== 3. pinned components"
python3 - "$SRV" <<'EOF'
import json, os, sys
srv = sys.argv[1]
def save(path, obj):
    p = os.path.join(srv, path + ".json"); os.makedirs(os.path.dirname(p), exist_ok=True); json.dump(obj, open(p, "w"))
def rel(tag, pre=False): return {"tag_name": tag, "prerelease": pre, "draft": False, "assets": [], "html_url": f"https://github.com/x/releases/tag/{tag}", "published_at": "2026-12-01T00:00:00Z"}
save("repos/luuumi-dev/nullarc/releases", [rel("v0.5.0-alpha", True), rel("v0.4.0-alpha", True)])
save("repos/luuumi-dev/nullarc", {"default_branch": "master"})
save("repos/luuumi-dev/nullarc/compare/9dd76b604fca5e0125bd3caa5723df0f611ff27f...master", {"ahead_by": 2, "commits": [
    {"sha": "a" * 40, "commit": {"message": "PhxBringup: match 15bf (Phoenix 780M)\n\nlong text", "committer": {"date": "2026-11-20T00:00:00Z"}}},
    {"sha": "b" * 40, "commit": {"message": "PhxAccel: fix a page fault on resume", "committer": {"date": "2026-11-28T00:00:00Z"}}}]})
save("repos/nullmoth/nvidia-macos-driver/releases", [rel("v3.1")])
save("repos/nullmoth/nvidia-macos-driver", {"default_branch": "main"})
save("repos/nullmoth/nvidia-macos-driver/compare/45040e97f705e7de684f8dac45ff71ade72a31ba...main", {"ahead_by": 0, "commits": []})
save("repos/Howarddj/opencore-partmgr/releases", [rel("v1.2")])
save("repos/acidanthera/OpenCorePkg/releases", [rel("1.0.8"), rel("1.0.7")])
EOF
mkdir -p "$T/efivars"; printf '\x06\x00\x00\x00REL-107-2025-11-03' > "$T/efivars/opencore-version-4d1fda02-38c7-4a6a-9cc6-4bcca8b30102"
o=$(OSXLOQ_EFIVARS="$T/efivars" U '
for r in u.check_pinned(u.load_catalog(sys.argv[1])):
    print(r["name"], "|", r["uses"], "|", r["latest"], "|", r["status"], "|", r["ahead"], "|", r["commits"][:1])' "$T/kits" 2>&1)
grep -q "^nullarc (Radeon 780M driver) | v0.4.0-alpha | v0.5.0-alpha | new release | 2 | \[('bbbbbbb', '2026-11-28', 'PhxAccel: fix a page fault on resume')\]" <<<"$o" \
    && ok "graphics: nullarc's new prerelease and the 2 commits since the pinned one (newest first)" || bad "nullarc" "$o"
grep -q "^NullMoth (RTX 4060 driver) | v3.1 | v3.1 | up to date | 0" <<<"$o" && ok "graphics: NullMoth up to date at its pinned commit" || bad "NullMoth" "$o"
grep -q "^AirPort_RTW89 (Realtek Wi-Fi) | v0.7.1-BETA |  | error" <<<"$o" && ok "a project GitHub can't answer for is an error row, the rest still checked" || bad "error row" "$o"
grep -q "^OpenCore | 1.0.7 | 1.0.8 | new release" <<<"$o" && ok "OpenCore: 1.0.7 read from NVRAM (opencore-version), 1.0.8 released" || bad "OpenCore" "$o"
o=$(OSXLOQ_CACHE_DIR="$T/cache2" OSXLOQ_CACHE_TTL=600 U '[u.get_json("/repos/acidanthera/OpenCorePkg/releases?per_page=3") for _ in range(3)]' 2>&1
     n1=$(grep -c "OpenCorePkg/releases?per_page=3" "$SRV/requests.log" || true)
     OSXLOQ_CACHE_DIR="$T/cache2" OSXLOQ_CACHE_TTL=0 U 'print(u.get_json("/repos/acidanthera/OpenCorePkg/releases?per_page=3")[0]["tag_name"])' 2>&1
     echo "N1 $n1"; grep -c "^304 .*OpenCorePkg/releases?per_page=3" "$SRV/requests.log")
grep -q "^N1 1$" <<<"$o" && grep -q "^1.0.8$" <<<"$o" && [ "$(tail -1 <<<"$o")" = 1 ] \
    && ok "GitHub cache: 3 checks within 10 minutes ask once; later, an unchanged answer comes back as 304 (not counted)" \
    || bad "cache" "$o"

o=$(python3 - "$R" <<'EOF'
import json, re, sys
R = sys.argv[1]; cat = json.load(open(f"{R}/opencore-kit/updates.json")); p = {x["repo"]: x for x in cat["pinned"]}
bc = open(f"{R}/build-combined.sh").read(); w = open(f"{R}/opencore-kit/wifi/fetch-realtek-wifi.sh").read()
pm = open(f"{R}/opencore-kit/partmgr/fetch-partmgr.sh").read()
g = lambda k: re.search(rf"\b{k}=(\S+)", bc).group(1).rstrip(";")
bad = []
for repo, tag, commit in (("luuumi-dev/nullarc", g("NA_TAG"), g("NA_COMMIT")), ("nullmoth/nvidia-macos-driver", g("NM_TAG"), g("NM_COMMIT"))):
    if (p[repo]["tag"], p[repo]["commit"]) != (tag, commit): bad.append(f"{repo}: {p[repo]['tag']} {p[repo]['commit'][:7]} vs {tag} {commit[:7]}")
rt = re.search(r"AirPort_RTW89/releases/download/(\S+)", w).group(1)
if p["FranciumOS-org/AirPort_RTW89"]["tag"] != rt: bad.append(f"AirPort_RTW89 {rt}")
if p["Howarddj/opencore-partmgr"]["tag"] != "v" + re.search(r"^VERSION=(\S+)", pm, re.M).group(1): bad.append("partmgr")
kit = {k[:-5] for k in __import__("os").listdir(f"{R}/opencore-kit/EFI-additions/OC/Kexts")}
known = {k["kext"] for k in cat["kexts"]} | set(cat["managed"])
if kit - known: bad.append(f"kit kexts in neither list: {sorted(kit - known)}")
print("\n".join(bad) or "OK")
EOF
)
[ "$o" = OK ] && ok "updates.json pins match build-combined.sh and the fetch scripts; every kit kext is listed" || bad "pins" "$o"

echo "== 4. the window"
cat > "$T/drive.py" <<'EOF'
import os, sys, time
import osxloq_setup as m
mode = sys.argv[1]
app = m.App(); app.update()
def pump(secs, until=lambda: False):
    end = time.time() + secs
    while time.time() < end and not until():
        app.update(); time.sleep(0.05)
if mode == "start":
    pump(8, lambda: getattr(app, "offer_dialog", None) is not None)
    d = getattr(app, "offer_dialog", None)
    print("OFFER", bool(d and d.winfo_exists()), app.app_info and app.app_info["latest"])
    print("SIDEBAR", app.ver_label.cget("text").splitlines()[0])
    if d:
        # "Skip this version"
        for w in d.winfo_children()[0].winfo_children()[-1].winfo_children():
            if w.cget("text") == "Skip this version":
                w.invoke()
    print("SKIP", app.settings["skip_version"])
elif mode == "again":
    pump(5, lambda: app.app_info is not None)
    pump(1)
    print("OFFER", getattr(app, "offer_dialog", None) is not None, app.app_info and app.app_info["latest"])
else:
    app.efi_var.set(os.environ["EFI"]); app.show("updates")    # checks the app and the kexts by itself
    app.upd_tab("pinned")                                        # the first visit to this tab checks it
    pump(20, lambda: app.kext_rows and app.pinned_rows and not app.bg_busy)
    print("APP", app.app_lab.cget("text"), app.btn_appupd.instate(["!disabled"]))
    print("KEXTS", len(app.kext_rows), sorted(app.kt.item(i, "values")[0] for i in app.kt.selection()))
    print("KBTN", app.btn_kupd.cget("text"))
    app.pt.selection_set("0"); app.update()
    print("TAB", app.upd_tabs["pinned"][1].winfo_ismapped(), app.upd_tabs["kexts"][1].winfo_ismapped())
    print("PIN", app.pt.item("0", "values")[3], "|", " / ".join(app.pt_note.cget("text").splitlines()))
    app.update(); time.sleep(0.3); app.update()
    os.system(f"import -window {app.winfo_id()} {os.environ['SHOT']}")
    app.upd_tab("kexts"); app.update(); time.sleep(0.3); app.update()
    os.system(f"import -window {app.winfo_id()} {os.environ['SHOT'].replace('.png', '-kexts.png')}")
for i in app.tk.call("after", "info"):
    app.after_cancel(i)
app.destroy()
EOF
XV=(xvfb-run -a -s "-screen 0 1280x900x24")
o=$(cd "$T" && env -u OSXLOQ_NO_UPDATE_CHECK HOME="$T/whome" OSXLOQ_CONFIG_HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" "${XV[@]}" "$PY" "$T/drive.py" start 2>&1)
grep -q "^OFFER True $NEWV" <<<"$o" && grep -q "^SIDEBAR v$VER  ·  v$NEWV available" <<<"$o" \
    && ok "at startup: v$NEWV offered in a dialog, and the sidebar says so" || bad "startup offer" "$o"
grep -q "^SKIP $NEWV" <<<"$o" && grep -q "\"skip_version\": \"$NEWV\"" "$T/whome/.config/osxloq-setup/settings.json" \
    && ok "Skip this version is remembered (settings.json)" || bad "skip" "$o"
o=$(cd "$T" && env -u OSXLOQ_NO_UPDATE_CHECK HOME="$T/whome" OSXLOQ_CONFIG_HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" "${XV[@]}" "$PY" "$T/drive.py" again 2>&1)
grep -q "^OFFER False $NEWV" <<<"$o" && ok "next start: the skipped version is not offered again" || bad "skipped again" "$o"
o=$(cd "$T" && HOME="$T/whome" OSXLOQ_CONFIG_HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" OSXLOQ_NO_UPDATE_CHECK=1 EFI="$E" SHOT="${SHOT:-$T/updates.png}" \
    OSXLOQ_EFIVARS="$T/efivars" "${XV[@]}" "$PY" "$T/drive.py" page 2>&1)
grep -q "^APP v$VER · v$NEWV is available True" <<<"$o" && ok "Updates page: the newer app and its Update button" || bad "page app row" "$o"
grep -q "^KEXTS $(ls -d "$E"/OC/Kexts/*.kext | wc -l) \['ECEnabler', 'VoodooI2C', 'VoodooI2CHID'\]" <<<"$o" && grep -q "^KBTN Update 3 selected" <<<"$o" \
    && ok "Updates page: every kext listed, the outdated ones selected" || bad "page kexts" "$o"
grep -q "^PIN new release | .*PhxAccel: fix a page fault on resume" <<<"$o" && grep -q "^TAB 1 0" <<<"$o" && ok "Updates page: nullarc's news and its recent commits shown" || bad "page pinned" "$o"
o=$(HOME="$T/whome" OSXLOQ_CONFIG_HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" OSXLOQ_EFIVARS="$T/efivars" "$PY" "$R/apps/osxloq-setup/osxloq_setup.py" --check-updates "$E" 2>&1)
grep -q "^! osxLOQ Setup v$NEWV is available" <<<"$o" && grep -q "^! VoodooI2C  *2.9.1  *2.9.2  *update" <<<"$o" && grep -q "^! OpenCore .*new release" <<<"$o" \
    && ok "--check-updates prints the same without the window" || bad "--check-updates" "$o"

echo "== updates: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
