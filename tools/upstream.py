#!/usr/bin/env python3
"""Bring what osxLOQ builds from up to date: the kexts the OpenCore kit ships, the graphics driver sources
(nullarc, NullMoth: build-combined.sh), the Realtek Wi-Fi driver and the Partition Manager (their fetch scripts) and
PyInstaller (build-apps.sh). Run by .github/workflows/upstream.yml; tools/upstream.json lists the sources.

  upstream.py check [--track kit|graphics|all]      what is newer upstream (no changes)
  upstream.py apply [--track ...] [--notes FILE]    make the changes, bump osxLOQ Setup's patch version; prints JSON
                                                    {"changed": bool, "version": "x.y.z", "items": [...]}

The versions in use are read from the files themselves. Downloads are checked against the SHA-256 GitHub publishes where
it publishes one; the fetch scripts and build-combined.sh get the measured SHA-256 written in, as before. A kext is only
replaced by the same bundle (CFBundleIdentifier). The track split keeps a graphics release that needs porting (its
combined patch no longer applies) from holding back the kit's updates: each track is tested and released on its own.
Test hooks: OSXLOQ_GITHUB_API (see apps/osxloq-setup/updates.py), OSXLOQ_PYPI (base URL for PyPI's JSON API).
"""
import argparse, hashlib, json, os, plistlib, re, shutil, sys, tempfile, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "apps", "osxloq-setup"))
import updates as u  # noqa: E402  (GitHub access, versions, downloads: shared with the app's self-update)

PYPI = os.environ.get("OSXLOQ_PYPI", "https://pypi.org").rstrip("/")


def rd(rel):
    with open(os.path.join(ROOT, rel)) as f:
        return f.read()


def wr(rel, text):
    with open(os.path.join(ROOT, rel), "w") as f:
        f.write(text)


def sha_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def fetch_asset(rel, asset, work):
    """Download an asset; checked against the published SHA-256 where there is one. Returns (path, sha256)."""
    p = os.path.join(work, asset["name"])
    want = u.asset_hash(rel, asset)
    got = u.download(u.asset_url(asset)[0], p, want)
    return p, got, bool(want)


def find_asset(rel, pattern):
    return next((a for a in rel.get("assets", []) if re.search(pattern, a["name"])), None)


# ----------------------------------------------------------------------------------- kexts
def pick_kext_zip(rel, kext):
    """The release zip for a kext: no DEBUG/dSYM; one named after the kext first, then RELEASE."""
    zs = [a for a in rel.get("assets", []) if a["name"].lower().endswith(".zip")
          and not re.search(r"debug|dsym|source", a["name"], re.I)]
    k = kext.lower()
    zs.sort(key=lambda a: (not a["name"].lower().startswith(k), "release" not in a["name"].lower(), a["name"]))
    return zs[0] if zs else None


def kext_from(unpacked, kext):
    hits = [os.path.join(r, d) for r, ds, _ in os.walk(unpacked) for d in ds if d == kext + ".kext" and "__MACOSX" not in r]
    return min(hits, key=lambda p: p.count(os.sep)) if hits else None


def kexts(cat, apply, work, log):
    kd = os.path.join(ROOT, cat["kexts_dir"]); items = []
    have = {k["kext"]: u.kext_info(os.path.join(kd, k["kext"] + ".kext")) for k in cat["kexts"]}
    rels = {}
    for k in cat["kexts"]:
        info = have.get(k["kext"])
        if not info:
            log(f"! {k['kext']}.kext is listed but not in {cat['kexts_dir']}"); continue
        if k["repo"] not in rels:
            try:
                rels[k["repo"]] = u.newest(u.releases(k["repo"]))
            except u.UpdateError as e:
                log(f"! {k['repo']}: {e}"); rels[k["repo"]] = None
        rel = rels[k["repo"]]
        if not rel:
            continue
        yours = (have.get(k["version_of"]) or {}).get("version") if k.get("version_of") else info["version"]
        if not u.newer(rel["tag_name"], yours or "0"):
            continue
        items.append({"track": "kit", "name": f"{k['kext']}.kext", "old": yours, "new": u.vstr(rel["tag_name"]),
                      "url": rel.get("html_url"), "rel": rel, "kext": k["kext"], "id": info["id"]})
    if apply:
        zips = {}
        for it in items:
            a = pick_kext_zip(it["rel"], it["kext"])
            if not a:
                raise u.UpdateError(f"{it['kext']}: release {it['new']} has no zip")
            if a["browser_download_url"] not in zips:
                p, sha, verified = fetch_asset(it["rel"], a, work)
                out = p + ".d"; u._unzip(p, out); zips[a["browser_download_url"]] = out
                log(f"✓ {a['name']} ({'SHA-256 matches the release' if verified else 'no published hash; sha256 ' + sha[:16]})")
            src = kext_from(zips[a["browser_download_url"]], it["kext"])
            if not src:
                raise u.UpdateError(f"{it['kext']}.kext is not in {a['name']}")
            new = u.kext_info(src) or {}
            if new.get("id") != it["id"]:
                raise u.UpdateError(f"{it['kext']}.kext in {a['name']} is {new.get('id')}, ours is {it['id']}")
            it["src"] = src; it["new"] = new.get("version") or it["new"]
        for it in items:          # every kext checked first: a refusal leaves all of them as they were
            dst = os.path.join(kd, it["kext"] + ".kext")
            shutil.rmtree(dst); shutil.copytree(it["src"], dst, symlinks=True)
            log(f"✓ {it['kext']}.kext {it['old']} -> {it['new']}")
    return items


# ----------------------------------------------------------------------------------- graphics (build-combined.sh)
def graphics(cat, apply, work, log):
    items = []
    bc = rd("build-combined.sh")
    for g in cat["graphics"]:
        P = g["prefix"]
        var = lambda k: re.search(rf"\b{k}=(\S+?)(;|\s|$)", bc).group(1)
        tag, commit, fname, sha = var(f"{P}_TAG"), var(f"{P}_COMMIT"), var(g["file_var"]), var(g["file_var"] + "_SHA")
        rel = u.newest(u.releases(g["repo"]), allow_pre=g.get("prerelease", False))
        if not rel or not u.newer(rel["tag_name"], tag):
            continue
        a = find_asset(rel, g["asset"])
        if not a:
            log(f"! {g['name']} {rel['tag_name']}: no asset matching {g['asset']} yet"); continue
        it = {"track": "graphics", "name": g["name"], "old": tag, "new": rel["tag_name"], "url": rel.get("html_url")}
        items.append(it)
        if apply:
            new_commit = u.get_json(f"/repos/{g['repo']}/commits/{rel['tag_name']}")["sha"]
            p, new_sha, verified = fetch_asset(rel, a, work)
            log(f"✓ {a['name']} ({'SHA-256 matches the release' if verified else 'no published hash; measured ' + new_sha[:16]})")
            stem = lambda n: re.sub(r"\.(zip|tar\.gz)$", "", n)
            bc = re.sub(rf"\b{P}_TAG={re.escape(tag)}", f"{P}_TAG={rel['tag_name']}", bc)
            bc = re.sub(rf"\b{P}_COMMIT={commit}", f"{P}_COMMIT={new_commit}", bc)
            bc = re.sub(rf"\b{g['file_var']}_SHA={sha}", f"{g['file_var']}_SHA={new_sha}", bc)
            bc = bc.replace(fname, a["name"]).replace(f"/{stem(fname)}\"", f"/{stem(a['name'])}\"")
            log(f"✓ {g['name']} {tag} -> {rel['tag_name']} (commit {new_commit[:7]})")
    if apply and items:
        wr("build-combined.sh", bc)
    return items


# ----------------------------------------------------------------------------------- fetch scripts, PyInstaller
def realtek(cat, apply, work, log):
    c = cat["realtek"]; s = rd(c["file"])
    tag = re.search(r"AirPort_RTW89/releases/download/(\S+)", s).group(1)
    m = re.search(r"^FILES=\"(AirPort_RTW89-(\S+)\.zip) ([0-9a-f]{64}) ", s, re.M)
    fname, ver, sha = m.group(1), m.group(2), m.group(3)
    rel = u.newest(u.releases(c["repo"]), allow_pre=c.get("prerelease", False))
    if not rel or not u.newer(rel["tag_name"], tag):
        return []
    a = find_asset(rel, c["asset"])
    if not a:
        log(f"! {c['name']} {rel['tag_name']}: no asset matching {c['asset']}"); return []
    nver = re.sub(r"^AirPort_RTW89-|\.zip$", "", a["name"])
    it = {"track": "kit", "name": c["name"], "old": tag, "new": rel["tag_name"], "url": rel.get("html_url")}
    if apply:
        _, nsha, verified = fetch_asset(rel, a, work)
        s = s.replace(tag, rel["tag_name"]).replace(fname, a["name"]).replace(sha, nsha)
        s = s.replace(f"AirPort_RTW89 {ver}", f"AirPort_RTW89 {nver}")
        wr(c["file"], s); log(f"✓ {c['name']} {tag} -> {rel['tag_name']} ({'verified' if verified else 'measured'} {nsha[:16]})")
    return [it]


def partmgr(cat, apply, work, log):
    c = cat["partmgr"]; s = rd(c["file"])
    ver = re.search(r"^VERSION=(\S+)", s, re.M).group(1); sha = re.search(r"^SHA256=(\S+)", s, re.M).group(1)
    rel = u.newest(u.releases(c["repo"]))
    if not rel or not u.newer(rel["tag_name"], ver):
        return []
    a = find_asset(rel, "^" + re.escape(c["asset"]) + "$")
    if not a:
        return []
    nver = u.vstr(rel["tag_name"])
    it = {"track": "kit", "name": c["name"], "old": ver, "new": nver, "url": rel.get("html_url")}
    if apply:
        _, nsha, verified = fetch_asset(rel, a, work)
        s = re.sub(r"^VERSION=\S+", f"VERSION={nver}", s, flags=re.M).replace(sha, nsha)
        wr(c["file"], s); log(f"✓ {c['name']} {ver} -> {nver}")
    return [it]


def pyinstaller(cat, apply, work, log):
    c = cat["pyinstaller"]; s = rd(c["file"])
    ver = re.search(rf"^{c['var']}=(\S+)", s, re.M).group(1)
    req = urllib.request.Request(f"{PYPI}/pypi/pyinstaller/json", headers={"User-Agent": u.UA})
    try:
        with urllib.request.urlopen(req, timeout=20, context=u._context() if PYPI.startswith("https") else None) as r:
            latest = json.load(r)["info"]["version"]
    except OSError as e:
        log(f"! PyPI: {e}"); return []
    if not u.newer(latest, ver):
        return []
    it = {"track": "kit", "name": c["name"], "old": ver, "new": latest, "url": f"https://pypi.org/project/pyinstaller/{latest}/"}
    if apply:
        wr(c["file"], re.sub(rf"^{c['var']}=\S+", f"{c['var']}={latest}", s, flags=re.M)); log(f"✓ PyInstaller {ver} -> {latest}")
    return [it]


# ----------------------------------------------------------------------------------- version, notes
def bump_version():
    app = "apps/osxloq-setup/osxloq_setup.py"
    s = rd(app); old = re.search(r'^VERSION = "([^"]+)"', s, re.M).group(1)
    a, b, c = (int(x) for x in old.split("."))
    new = f"{a}.{b}.{c + 1}"
    wr(app, s.replace(f'VERSION = "{old}"', f'VERSION = "{new}"', 1))
    for rel, pat in (("ci/test-apps.sh", r"\bVER=" + re.escape(old) + r"\b"),
                     ("apps/osxloq-setup/packaging/README.md", re.escape(old))):
        t = rd(rel); wr(rel, re.sub(pat, lambda m: m.group(0).replace(old, new), t))
    return old, new


def notes(items, version):
    lines = [f"osxLOQ Setup {version}: updated automatically from upstream by the Upstream updates workflow, "
             "after the Linux and macOS test suites passed.", ""]
    for it in items:
        lines.append(f"- **{it['name']}** {it['old']} → {it['new']}" + (f" ([release]({it['url']}))" if it.get("url") else ""))
    lines += ["", "The release carries the app (osxloq-setup.zip, installed by the app's own update check) and, when the "
              "macOS build ran, the post-install bundle for the USB stick (osxLOQ-postinstall.tar.gz)."]
    return "\n".join(lines) + "\n"


TRACKS = {"kit": (kexts, realtek, partmgr, pyinstaller), "graphics": (graphics,)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=("check", "apply"))
    ap.add_argument("--track", default="all", choices=("kit", "graphics", "all"))
    ap.add_argument("--notes")
    a = ap.parse_args()
    cat = json.loads(rd("tools/upstream.json"))
    log = lambda m: print(m, file=sys.stderr)
    work = tempfile.mkdtemp(prefix="upstream-")
    items, errors = [], []
    try:
        for t in (("kit", "graphics") if a.track == "all" else (a.track,)):
            for fn in TRACKS[t]:
                try:
                    items += fn(cat, a.cmd == "apply", work, log)
                except u.UpdateError as e:
                    errors.append(f"{fn.__name__}: {e}"); log(f"✗ {fn.__name__}: {e}")
    finally:
        shutil.rmtree(work, ignore_errors=True)
    out = {"changed": bool(items) and a.cmd == "apply", "items": [{k: v for k, v in i.items() if k in
           ("track", "name", "old", "new", "url")} for i in items], "errors": errors}
    if a.cmd == "check":
        for i in items:
            log(f"! {i['name']}: {i['old']} -> {i['new']}")
        if not items:
            log("✓ everything is up to date")
    elif items:
        out["old_version"], out["version"] = bump_version()
        if a.notes:
            with open(a.notes, "w") as f:
                f.write(notes(out["items"], out["version"]))
    print(json.dumps(out))
    sys.exit(1 if errors and not items else 0)


if __name__ == "__main__":
    main()
