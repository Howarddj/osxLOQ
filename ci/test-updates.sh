#!/bin/bash
# CI: osxLOQ Setup's own updates (apps/osxloq-setup/updates.py, the Updates page), against a local stand-in for GitHub
# (ci/fake-github.py). What the app is built from is brought up to date on GitHub instead: ci/test-upstream.sh.
#   ci/test-updates.sh <repo root> [python with tkinter]        (needs apps/dist/osxloq-setup.zip: apps/build-apps.sh)
# 1. the app: the newest apps-v* release (not drafts, prereleases or other tags), its zip checked against the asset
#    digest or SHA256SUMS (a mismatch or no hash at all is refused), installed with its install.sh
# 2. GitHub's answers are cached 10 minutes, then revalidated with ETags (a 304 doesn't count against the limit)
# 3. the window: the startup check offers the update (once per version when skipped), the Updates page fills its tables
set -uo pipefail
R=$(cd "${1:-.}" && pwd); PY=${2:-python3}
T=$(mktemp -d); chmod 755 "$T"; SRV=$T/srv; mkdir -p "$SRV"
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
ZIP="$R/apps/dist/osxloq-setup.zip"; [ -f "$ZIP" ] || { echo "build the apps first (apps/build-apps.sh)"; exit 1; }
VER=$(python3 -c "import re;print(re.search(r'VERSION = \"([^\"]+)\"', open('$R/apps/osxloq-setup/osxloq_setup.py').read()).group(1))")

# osxLOQ is private: the stand-in answers its releases only with the token; release files come through the API's redirect
FAKE_PRIVATE=/repos/Howarddj/osxLOQ python3 "$R/ci/fake-github.py" "$SRV" "$T/port" & SRVPID=$!
trap 'kill $SRVPID 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
API="http://127.0.0.1:$(cat "$T/port")"; export OSXLOQ_GITHUB_API="$API"
export OSXLOQ_CACHE_DIR="$T/cache" OSXLOQ_CACHE_TTL=0     # every check asks the server (with the ETag)
export PYTHONPATH="$R/apps/osxloq-setup:$R/apps/common"
# the token the app finds: GH_TOKEN here; one test takes it from a GitHub CLI (fake) and one has none
mkdir -p "$T/gh-bin" "$T/nogh-bin"; printf '#!/bin/sh\n[ "$1 $2" = "auth token" ] && echo test-token\n' > "$T/gh-bin/gh"; chmod +x "$T/gh-bin/gh"
for c in bash python3 sed grep env mktemp cat; do ln -sf "$(command -v $c)" "$T/nogh-bin/$c"; done
export GH_TOKEN=test-token; unset GITHUB_TOKEN
U() { "$PY" -c "import sys, updates as u; $1" "${@:2}"; }

python3 - "$SRV" "$API" "$ZIP" "$VER" <<'EOF'
import hashlib, itertools, json, os, sys, shutil
srv, api, zp, ver = sys.argv[1:]
storage = api.replace("127.0.0.1", "localhost")     # another host, like GitHub's file storage
ids, redirects = itertools.count(1), {}
def sha(p): return hashlib.sha256(open(p, "rb").read()).hexdigest()
def put(path, src):
    d = os.path.join(srv, path); os.makedirs(os.path.dirname(d), exist_ok=True); shutil.copy(src, d); return d
def asset(name, path, digest=True):
    n = next(ids); redirects[f"/repos/Howarddj/osxLOQ/releases/assets/{n}"] = f"{storage}/{path}"
    return {"name": name, "url": f"{api}/repos/Howarddj/osxLOQ/releases/assets/{n}", "browser_download_url": f"{storage}/{path}",
            "digest": f"sha256:{sha(os.path.join(srv, path))}" if digest else None}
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
sums = asset("SHA256SUMS", "dl/app/SHA256SUMS", digest=False)
json.dump({"tampered": rel(f"apps-v{newv}", [bad]), "sums": rel(f"apps-v{newv}", [nohash, sums]),
           "nohash": rel(f"apps-v{newv}", [nohash])}, open(os.path.join(srv, "cases.json"), "w"))
json.dump(redirects, open(os.path.join(srv, "redirects.json"), "w"))
EOF

echo "== 1. the app"
# the kit as the app sees it: kit/opencore, kit/tahoe
mkdir -p "$T/kits"; ln -s "$R/opencore-kit" "$T/kits/opencore"; ln -s "$R/tahoe-kit" "$T/kits/tahoe"
o=$(U 'a=u.check_app(sys.argv[1]); print(a["latest"], a["newer"], a["asset"]["name"])' "$VER" 2>&1)
NEWV=$(cut -d' ' -f1 <<<"$o")
[ "$(cut -d' ' -f2- <<<"$o")" = "True osxloq-setup.zip" ] && [ "$NEWV" != "$VER" ] \
    && ok "newest apps-v release found ($NEWV): drafts, prereleases and other tags ignored" || bad "check_app" "$o"
o=$(U 'a=u.check_app(sys.argv[1]); print(a["newer"])' "$NEWV" 2>&1)
[ "$o" = False ] && ok "the newest version itself: no update offered" || bad "check_app at the newest" "$o"
o=$(U 'print(u.newer("2.10.0","2.9.9"), u.newer("0.5.0-alpha","v0.4.0-alpha"), u.newer("1.0.0","1.0.0-beta"), u.newer("1.0","1.0.0"), u.same_version("v2.9.1","2.9.1"), u.newer("1.7.2","1.7.10"))')
[ "$o" = "True True True False True False" ] && ok "version order (2.10 > 2.9.9, release > prerelease, 1.0 = 1.0.0, v-prefix)" || bad "version order" "$o"
HOMEX="$T/home"; mkdir -p "$HOMEX"
o=$(HOME="$HOMEX" U '
import tempfile, subprocess, os
a=u.check_app(sys.argv[2]); w=tempfile.mkdtemp()
d=u.fetch_app(a, w); print("DIR", os.path.isfile(os.path.join(d, "install.sh")), os.access(os.path.join(d, "osxloq-setup"), os.X_OK))
subprocess.run(["bash", os.path.join(d, "install.sh")], check=True, stdout=subprocess.DEVNULL)' "$T/kits" "$VER" 2>&1)
grep -q "DIR True True" <<<"$o" && grep -q "^/repos/Howarddj/osxLOQ/releases/assets/" "$SRV/requests.log" \
    && ok "the app zip fetched through the API (private repository), its redirect followed without the token; SHA-256 checked" \
    || bad "fetch_app" "$o"
o=$(HOME="$HOMEX" "$HOMEX/.local/bin/osxloq-setup" --version 2>&1)
[ "$o" = "$VER" ] && [ -f "$HOMEX/.local/share/applications/osxloq-setup.desktop" ] \
    && ok "its install.sh installed it for the user (~/.local/bin/osxloq-setup --version: $o)" || bad "install.sh" "$o"
o=$(unset GH_TOKEN; PATH="$T/nogh-bin"; U 'u.check_app("1.0")' 2>&1)
grep -q "repository is private: log in to GitHub with the GitHub CLI (gh auth login)" <<<"$o" \
    && ok "no GitHub login: the check says the repository is private and how to log in" || bad "no token" "$o"
o=$(unset GH_TOKEN; PATH="$T/gh-bin:$PATH"; U 'print(u.token(), u.check_app("1.0")["latest"])' 2>&1)
[ "$o" = "test-token $NEWV" ] && ok "the token comes from the GitHub CLI's login (gh auth token)" || bad "gh token" "$o"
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

echo "== 2. GitHub cache"
o=$(OSXLOQ_CACHE_DIR="$T/cache2" OSXLOQ_CACHE_TTL=600 U '[u.get_json("/repos/Howarddj/osxLOQ/releases?per_page=3") for _ in range(3)]' 2>&1
     n1=$(grep -c "osxLOQ/releases?per_page=3" "$SRV/requests.log" || true)
     OSXLOQ_CACHE_DIR="$T/cache2" OSXLOQ_CACHE_TTL=0 U 'print(u.get_json("/repos/Howarddj/osxLOQ/releases?per_page=3")[2]["tag_name"])' 2>&1
     echo "N1 $n1"; grep -c "^304 .*osxLOQ/releases?per_page=3" "$SRV/requests.log")
grep -q "^N1 1$" <<<"$o" && grep -q "^v99.0$" <<<"$o" && [ "$(tail -1 <<<"$o")" = 1 ] \
    && ok "3 checks within 10 minutes ask GitHub once; later an unchanged answer comes back as 304 (not counted)" \
    || bad "cache" "$o"

echo "== 3. the window"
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
    app.show("updates")                                         # checks the app by itself
    pump(20, lambda: app.app_info is not None and not app.bg_busy)
    print("APP", app.app_lab.cget("text"), app.btn_appupd.instate(["!disabled"]))
    print("NOTES", app.notes_title.cget("text"), "|", app.notes.get("1.0", "end").strip().replace("\n", " / "))
    app.update(); time.sleep(0.3); app.update()
    os.system(f"import -window {app.winfo_id()} {os.environ['SHOT']}")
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
o=$(cd "$T" && HOME="$T/whome" OSXLOQ_CONFIG_HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" OSXLOQ_NO_UPDATE_CHECK=1 SHOT="${SHOT:-$T/updates.png}" \
    "${XV[@]}" "$PY" "$T/drive.py" page 2>&1)
grep -q "^APP v$VER · v$NEWV is available True" <<<"$o" && ok "Updates page: the newer app and its Update button" || bad "page app row" "$o"
grep -q "^NOTES What's new in v$NEWV | ## What's new / - an update check" <<<"$o" && ok "Updates page: the new version's release notes" || bad "page notes" "$o"
o=$(HOME="$T/whome" OSXLOQ_KIT_DIR="$T/kits" "$PY" "$R/apps/osxloq-setup/osxloq_setup.py" --check-updates 2>&1)
grep -q "^! osxLOQ Setup v$NEWV is available (you have v$VER)" <<<"$o" && ok "--check-updates prints the same without the window" || bad "--check-updates" "$o"

echo "== updates: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
