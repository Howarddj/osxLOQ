"""Updates for osxLOQ Setup, from GitHub releases. No window code here: osxloq_setup.py runs these in a thread.

- the app itself: the newest apps-v* release of Howarddj/osxLOQ, downloaded, checked against the SHA-256 GitHub publishes
  (the asset digest, else the release's SHA256SUMS) and installed with its install.sh
- the kexts in an EFI: each kext's project (opencore-kit/updates.json) and its newest release; a kext is downloaded,
  verified where the release publishes a hash, and checked to be the same bundle (CFBundleIdentifier) before
  update-kexts.sh replaces it on the ESP
- pinned components (the graphics driver osxLOQ builds from nullarc + NullMoth, the Realtek Wi-Fi driver, OpenCore):
  reported only, with the releases and commits since the pinned ones

Without an account GitHub allows 60 API calls an hour per network, and a full check makes about 30: answers are kept in
~/.cache/osxloq-setup/github with their ETag. Within 10 minutes the cached answer is used as is; after that GitHub is
asked with If-None-Match, and its "304 Not Modified" (not counted against the limit) reuses the cache.

Test hooks: OSXLOQ_GITHUB_API (an http:// base URL serving the same JSON), OSXLOQ_EFIVARS (a folder standing in for
/sys/firmware/efi/efivars), OSXLOQ_CACHE_DIR, OSXLOQ_CACHE_TTL (seconds). GITHUB_TOKEN, when set, is sent.
"""
import hashlib, json, os, plistlib, re, shutil, ssl, stat, time, urllib.error, urllib.request, zipfile

API = os.environ.get("OSXLOQ_GITHUB_API", "https://api.github.com").rstrip("/")
UA = "osxLOQ-Setup-updater"
CA_FILES = ("/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem",
            "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem", "/var/lib/ca-certificates/ca-bundle.pem")
OC_GUID = "4d1fda02-38c7-4a6a-9cc6-4bcca8b30102"


class UpdateError(Exception):
    pass


# ----------------------------------------------------------------------------------- network
def _context():
    # a PyInstaller app carries the OpenSSL of the machine it was built on, with that machine's certificate path:
    # use the distribution's bundle (SSL_CERT_FILE first)
    for f in (os.environ.get("SSL_CERT_FILE"),) + CA_FILES:
        if f and os.path.isfile(f):
            return ssl.create_default_context(cafile=f)
    return ssl.create_default_context()


def _open(url, accept="application/vnd.github+json", timeout=20, etag=None):
    if not (url.startswith("https://") or (url.startswith("http://") and "OSXLOQ_GITHUB_API" in os.environ)):
        raise UpdateError(f"refusing a non-HTTPS URL: {url}")
    h = {"User-Agent": UA, "Accept": accept}
    if etag:
        h["If-None-Match"] = etag
    if os.environ.get("GITHUB_TOKEN") and url.startswith(API):
        h["Authorization"] = "Bearer " + os.environ["GITHUB_TOKEN"]
    req = urllib.request.Request(url, headers=h)
    try:
        return urllib.request.urlopen(req, timeout=timeout, context=_context() if url.startswith("https") else None)
    except urllib.error.HTTPError as e:
        if e.code == 304:
            raise
        if e.code in (403, 429) and e.headers.get("X-RateLimit-Remaining") == "0":
            raise UpdateError("GitHub's hourly limit for checks from this network is used up; try again later") from None
        if e.code == 404:
            raise UpdateError(f"not found on GitHub: {url.replace(API, '')}") from None
        raise UpdateError(f"GitHub answered {e.code} for {url.replace(API, '')}") from None
    except (urllib.error.URLError, OSError) as e:
        raise UpdateError(f"no connection to GitHub ({getattr(e, 'reason', e)})") from None


def _cache_file(url):
    d = os.environ.get("OSXLOQ_CACHE_DIR") or os.path.join(os.path.expanduser("~"), ".cache", "osxloq-setup", "github")
    return os.path.join(d, hashlib.sha256(url.encode()).hexdigest()[:32] + ".json")


def get_json(path):
    url = API + path
    cf = _cache_file(url); cached = None
    try:
        with open(cf) as f:
            cached = json.load(f)
    except (OSError, ValueError):
        pass
    ttl = float(os.environ.get("OSXLOQ_CACHE_TTL", 600))
    if cached and time.time() - cached.get("at", 0) < ttl:
        return cached["data"]
    try:
        with _open(url, etag=cached.get("etag") if cached else None) as r:
            data = json.load(r); etag = r.headers.get("ETag")
    except urllib.error.HTTPError as e:      # 304: unchanged since the cached answer
        if e.code != 304 or not cached:
            raise UpdateError(f"GitHub answered {e.code} for {path}") from None
        data, etag = cached["data"], cached.get("etag")
    try:
        os.makedirs(os.path.dirname(cf), exist_ok=True)
        with open(cf + ".tmp", "w") as f:
            json.dump({"at": time.time(), "etag": etag, "data": data}, f)
        os.replace(cf + ".tmp", cf)
    except OSError:
        pass
    return data


def download(url, dest, sha256=None, progress=None):
    """Download to dest; with sha256 the file must match. Returns the file's SHA-256."""
    h = hashlib.sha256(); n = 0
    with _open(url, accept="application/octet-stream", timeout=60) as r, open(dest, "wb") as f:
        total = int(r.headers.get("Content-Length") or 0)
        while True:
            b = r.read(1 << 16)
            if not b:
                break
            f.write(b); h.update(b); n += len(b)
            if progress and total:
                progress(n, total)
    got = h.hexdigest()
    if sha256 and got.lower() != sha256.lower():
        os.unlink(dest)
        raise UpdateError(f"{os.path.basename(dest)}: SHA-256 {got[:16]}… does not match the published {sha256[:16]}…")
    return got


# ----------------------------------------------------------------------------------- versions
def vparse(s):
    """'v2.9.1', 'apps-v2.4.0', '0.4.0-alpha', '1.0.3' -> ((2, 9, 1), is_prerelease)."""
    s = (s or "").strip()
    m = re.search(r"(\d+(?:\.\d+)*)(.*)$", s)
    if not m:
        return (), False
    nums = tuple(int(x) for x in m.group(1).split("."))
    while len(nums) > 1 and nums[-1] == 0:
        nums = nums[:-1]
    return nums, bool(re.search(r"alpha|beta|rc|pre|dev", m.group(2), re.I))


def newer(a, b):
    """True when version a is newer than b (a release beats a prerelease of the same number)."""
    (na, pa), (nb, pb) = vparse(a), vparse(b)
    return na > nb or (na == nb and pb and not pa)


def same_version(a, b):
    return vparse(a) == vparse(b)


def releases(repo, n=15):
    return [r for r in get_json(f"/repos/{repo}/releases?per_page={n}") if not r.get("draft")]


def newest(rels, prefix="", allow_pre=False):
    """The newest release whose tag starts with prefix; prereleases only when allowed, or when there is nothing else."""
    rels = [r for r in rels if r.get("tag_name", "").startswith(prefix)]
    stable = [r for r in rels if not r.get("prerelease")]
    pool = rels if allow_pre or not stable else stable
    best = None
    for r in pool:
        if best is None or newer(r["tag_name"][len(prefix):], best["tag_name"][len(prefix):]):
            best = r
    return best


def asset_hash(rel, asset, tmp=None):
    """The SHA-256 GitHub publishes for an asset: its digest, else the release's SHA256SUMS. None when neither."""
    d = asset.get("digest") or ""
    if d.startswith("sha256:"):
        return d[7:]
    sums = next((a for a in rel.get("assets", []) if a["name"].upper() in ("SHA256SUMS", "SHA256SUMS.TXT")), None)
    if sums:
        with _open(sums["browser_download_url"], accept="application/octet-stream") as r:
            for line in r.read().decode("utf-8", "replace").splitlines():
                p = line.split()
                if len(p) >= 2 and p[-1].lstrip("*").split("/")[-1] == asset["name"]:
                    return p[0]
    return None


# ----------------------------------------------------------------------------------- the app
def check_app(current, cat):
    a = cat["app"]
    rel = newest(releases(a["repo"]), a["tag_prefix"])
    if not rel:
        return {"latest": None, "newer": False}
    ver = rel["tag_name"][len(a["tag_prefix"]):]
    asset = next((x for x in rel.get("assets", []) if x["name"] == a["asset"]), None)
    return {"latest": ver, "newer": newer(ver, current), "release": rel, "asset": asset, "url": rel.get("html_url"),
            "notes": (rel.get("body") or "").strip()}


def fetch_app(info, workdir, progress=None):
    """Download and verify the app's zip, unpack it; returns the folder holding install.sh."""
    asset = info.get("asset")
    if not asset:
        raise UpdateError(f"release {info.get('latest')} has no {os.path.basename(str(asset))}: is it still being built?")
    want = asset_hash(info["release"], asset)
    if not want:
        raise UpdateError("the release publishes no SHA-256 for the app: not installing an unverified download")
    z = os.path.join(workdir, asset["name"])
    download(asset["browser_download_url"], z, want, progress)
    out = os.path.join(workdir, "unpacked")
    _unzip(z, out)
    inst = [os.path.dirname(p) for p in _walk(out) if os.path.basename(p) == "install.sh"]
    if not inst:
        raise UpdateError("the downloaded app has no install.sh")
    return min(inst, key=len)


# ----------------------------------------------------------------------------------- kexts
def kext_info(path):
    try:
        with open(os.path.join(path, "Contents", "Info.plist"), "rb") as f:
            d = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError):
        return None
    return {"id": d.get("CFBundleIdentifier"), "version": d.get("CFBundleShortVersionString") or d.get("CFBundleVersion")}


def efi_kexts(efi):
    """{name: path} for the kexts in EFI/OC/Kexts (folder names matched without case)."""
    oc = next((os.path.join(efi, d) for d in os.listdir(efi) if d.lower() == "oc"), None) if os.path.isdir(efi) else None
    kd = next((os.path.join(oc, d) for d in os.listdir(oc) if d.lower() == "kexts"), None) if oc else None
    if not kd:
        return {}
    return {d[:-5]: os.path.join(kd, d) for d in sorted(os.listdir(kd), key=str.lower) if d.lower().endswith(".kext")}


def check_kexts(efi, cat, log=None):
    """One row per kext in the EFI: name, yours, latest, status, note, plus what fetch_kexts needs."""
    track = {k["kext"]: k for k in cat["kexts"]}
    managed = cat.get("managed", {})
    rows, per_repo = [], {}
    for name, path in efi_kexts(efi).items():
        info = kext_info(path) or {}
        row = {"kext": name, "yours": info.get("version") or "?", "id": info.get("id"), "latest": "", "status": "", "note": ""}
        rows.append(row)
        if name in managed:
            row.update(status="managed", note=managed[name]); continue
        k = track.get(name)
        if not k:
            row.update(status="not tracked", note="not in osxLOQ's list of kext projects"); continue
        row["repo"] = k["repo"]; row["prerelease"] = k.get("prerelease", False)
        row["version_of"] = k.get("version_of")       # a plugin whose version is its package's (VoodooI2CHID 1.0)
        per_repo.setdefault(k["repo"], []).append(row)
    for repo, rs in per_repo.items():
        try:
            rel = newest(releases(repo), allow_pre=any(r["prerelease"] for r in rs))
        except UpdateError as e:
            for r in rs:
                r.update(status="error", note=str(e))
            continue
        if not rel:
            for r in rs:
                r.update(status="error", note="no releases")
            continue
        latest = rel["tag_name"]
        for r in rs:
            r["release"] = rel; r["latest"] = vstr(latest); r["url"] = rel.get("html_url")
            yours = r["yours"]
            if r["version_of"]:
                parent = next((x for x in rows if x["kext"] == r["version_of"]), None)
                yours = parent["yours"] if parent else yours
                r["note"] = f"updated with {r['version_of']}"
            if yours == "?":
                r["status"] = "unknown"
            elif newer(latest, yours):
                r["status"] = "update"
            elif same_version(latest, yours):
                r["status"] = "up to date"
            else:
                r["status"] = "newer"; r["note"] = r["note"] or "yours is newer than the latest release"
    if log:
        n = sum(1 for r in rows if r["status"] == "update")
        log(f"✓ {len(rows)} kexts in the EFI, {n} with a newer release" if n else f"✓ {len(rows)} kexts in the EFI, none outdated")
    return rows


def vstr(tag):
    m = re.search(r"\d.*$", tag or "")
    return m.group(0) if m else tag


def pick_asset(rel, kext):
    """The release zip for a kext: no DEBUG/dSYM; one named after the kext first, then RELEASE."""
    zs = [a for a in rel.get("assets", []) if a["name"].lower().endswith(".zip")
          and not re.search(r"debug|dsym|source", a["name"], re.I)]
    if not zs:
        return None
    k = kext.lower()
    zs.sort(key=lambda a: (not a["name"].lower().startswith(k), "release" not in a["name"].lower(), a["name"]))
    return zs[0]


def fetch_kexts(rows, staging, log=None):
    """Download the release of each row (once per zip), verify, and put <kext>.kext in staging. Returns the kexts."""
    got, zips = [], {}
    dl = os.path.join(staging, ".downloads"); os.makedirs(dl, exist_ok=True)
    for r in rows:
        a = pick_asset(r["release"], r["kext"])
        if not a:
            raise UpdateError(f"{r['kext']}: the release {r['latest']} has no zip")
        z = zips.get(a["browser_download_url"])
        if not z:
            z = os.path.join(dl, a["name"])
            want = asset_hash(r["release"], a)
            sha = download(a["browser_download_url"], z, want)
            if log:
                log(f"✓ {a['name']}: " + (f"SHA-256 matches {'the digest' if a.get('digest') else 'SHA256SUMS'}" if want
                                          else f"no published hash (downloaded over HTTPS; SHA-256 {sha[:16]}…)"))
            zips[a["browser_download_url"]] = z
        src = _kext_from_zip(z, r["kext"], os.path.join(dl, "x-" + os.path.basename(z)))
        if not src:
            raise UpdateError(f"{r['kext']}.kext is not in {os.path.basename(z)}")
        info = kext_info(src) or {}
        if r.get("id") and info.get("id") != r["id"]:
            raise UpdateError(f"{r['kext']}.kext in the release is {info.get('id')}, yours is {r['id']}: not replacing it")
        dest = os.path.join(staging, r["kext"] + ".kext")
        shutil.rmtree(dest, ignore_errors=True); shutil.copytree(src, dest, symlinks=True)
        got.append(r["kext"])
    shutil.rmtree(dl, ignore_errors=True)
    return got


def _kext_from_zip(z, kext, out):
    if not os.path.isdir(out):
        _unzip(z, out)
    hits = [p for p in _walk(out, dirs=True) if os.path.basename(p) == kext + ".kext" and "__MACOSX" not in p]
    return min(hits, key=lambda p: p.count(os.sep)) if hits else None


def _unzip(z, out):
    with zipfile.ZipFile(z) as zf:
        for m in zf.infolist():
            p = os.path.normpath(os.path.join(out, m.filename))
            if not p.startswith(os.path.abspath(out) + os.sep) and p != os.path.abspath(out):
                raise UpdateError(f"{os.path.basename(z)}: unsafe path {m.filename}")
            mode = m.external_attr >> 16
            if stat.S_ISLNK(mode):
                os.makedirs(os.path.dirname(p), exist_ok=True)
                target = zf.read(m).decode()
                if os.path.isabs(target) or ".." in target.split("/"):
                    raise UpdateError(f"{os.path.basename(z)}: unsafe link {m.filename}")
                os.symlink(target, p); continue
            zf.extract(m, out)
            if mode & 0o111 and not m.is_dir():
                os.chmod(p, 0o755)


def _walk(top, dirs=False):
    for root, ds, fs in os.walk(top):
        for x in (ds if dirs else fs):
            yield os.path.join(root, x)


# ----------------------------------------------------------------------------------- pinned components
def check_pinned(cat, log=None):
    """The graphics driver projects, the Realtek driver, OpenCore: newer releases and commits since the pinned ones."""
    rows = []
    for p in cat.get("pinned", []):
        row = {"name": p["name"], "uses": p.get("tag") or "", "latest": "", "commits": [], "ahead": 0, "note": p.get("note", ""),
               "url": f"https://github.com/{p['repo']}/releases", "status": ""}
        rows.append(row)
        try:
            rel = newest(releases(p["repo"]), allow_pre=p.get("prerelease", False))
            if rel:
                row["latest"] = rel["tag_name"]; row["url"] = rel.get("html_url") or row["url"]
                row["published"] = (rel.get("published_at") or "")[:10]
            if p.get("tag") and rel and newer(rel["tag_name"], p["tag"]):
                row["status"] = "new release"
            if p.get("commit"):
                repo = get_json(f"/repos/{p['repo']}")
                branch = repo.get("default_branch", "main")
                cmp = get_json(f"/repos/{p['repo']}/compare/{p['commit']}...{branch}")
                row["ahead"] = int(cmp.get("ahead_by") or 0)
                row["commits"] = [(c["sha"][:7], (c["commit"]["committer"].get("date") or "")[:10],
                                   c["commit"]["message"].splitlines()[0]) for c in reversed(cmp.get("commits", []))][:12]
                row["branch"] = branch
                if row["ahead"] and not row["status"]:
                    row["status"] = f"{row['ahead']} new commits"
        except UpdateError as e:
            row.update(status="error", note=str(e))
        if not row["status"]:
            row["status"] = "up to date"
    oc = cat.get("opencore")
    if oc:
        yours = opencore_version()
        row = {"name": "OpenCore", "uses": yours or "?", "latest": "", "commits": [], "ahead": 0, "status": "",
               "note": "booted OpenCore's version (NVRAM)" if yours else "not booted through OpenCore", "url": ""}
        try:
            rel = newest(releases(oc["repo"]))
            if rel:
                row.update(latest=rel["tag_name"], url=rel.get("html_url"), published=(rel.get("published_at") or "")[:10])
                row["status"] = "new release" if yours and newer(rel["tag_name"], yours) else "up to date" if yours else "—"
        except UpdateError as e:
            row.update(status="error", note=str(e))
        rows.append(row)
    if log:
        n = [r["name"] for r in rows if r["status"] not in ("up to date", "—", "error")]
        log(("! news for: " + ", ".join(n)) if n else "✓ pinned components: nothing new")
    return rows


def opencore_version():
    """'1.0.7' from the opencore-version NVRAM variable ('REL-107-2025-…'), when this boot came through OpenCore."""
    d = os.environ.get("OSXLOQ_EFIVARS", "/sys/firmware/efi/efivars")
    try:
        raw = open(os.path.join(d, f"opencore-version-{OC_GUID}"), "rb").read()[4:]
    except OSError:
        return None
    m = re.search(rb"(?:REL|DBG|NOP)-(\d)(\d)(\d)", raw)
    return f"{int(m.group(1))}.{int(m.group(2))}.{int(m.group(3))}" if m else None


# ----------------------------------------------------------------------------------- settings
def settings_path(home):
    return os.path.join(home, ".config", "osxloq-setup", "settings.json")


def load_settings(home):
    try:
        with open(settings_path(home)) as f:
            s = json.load(f)
    except (OSError, ValueError):
        s = {}
    s.setdefault("check_on_start", True); s.setdefault("skip_version", "")
    return s


def save_settings(home, s, owner=None):
    p = settings_path(home)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p + ".tmp", "w") as f:
        json.dump(s, f, indent=1)
    os.replace(p + ".tmp", p)
    if owner and os.geteuid() == 0:      # started with sudo: the file stays the user's
        for x in (os.path.dirname(p), p):
            os.chown(x, owner[0], owner[1])


def load_catalog(kit):
    with open(os.path.join(kit, "opencore", "updates.json")) as f:
        return json.load(f)
