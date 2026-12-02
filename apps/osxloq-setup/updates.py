"""osxLOQ Setup's own updates, from GitHub releases. No window code here: osxloq_setup.py runs these in a thread.

The newest apps-v* release of Howarddj/osxLOQ is downloaded, checked against the SHA-256 GitHub publishes (the asset
digest, else the release's SHA256SUMS; a release with neither is not installed) and installed with its install.sh.
Kexts, the graphics driver and the other components are not updated here: .github/workflows/upstream.yml brings them
in (tools/upstream.py, which shares the GitHub and version helpers below), tests them and publishes a new release.

Without an account GitHub allows 60 API calls an hour per network, and a full check makes about 30: answers are kept in
~/.cache/osxloq-setup/github with their ETag. Within 10 minutes the cached answer is used as is; after that GitHub is
asked with If-None-Match, and its "304 Not Modified" (not counted against the limit) reuses the cache.

Howarddj/osxLOQ is private: GitHub answers 404 without credentials. The token comes from GITHUB_TOKEN / GH_TOKEN, else
from the GitHub CLI (`gh auth token`, run as the desktop user when the app was started with sudo), the same login
get-postinstall.sh uses. Release files are then fetched through the API (assets/<id>), whose redirect to GitHub's file
storage must not carry the token: it is dropped whenever a redirect leaves the API's host.

Test hooks: OSXLOQ_GITHUB_API (an http:// base URL serving the same JSON), OSXLOQ_EFIVARS (a folder standing in for
/sys/firmware/efi/efivars), OSXLOQ_CACHE_DIR, OSXLOQ_CACHE_TTL (seconds). GITHUB_TOKEN, when set, is sent.
"""
import hashlib, json, os, plistlib, pwd, re, shutil, ssl, stat, subprocess, time, urllib.error, urllib.parse, urllib.request, zipfile

API = os.environ.get("OSXLOQ_GITHUB_API", "https://api.github.com").rstrip("/")
UA = "osxLOQ-Setup-updater"
CA_FILES = ("/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem",
            "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem", "/var/lib/ca-certificates/ca-bundle.pem")
APP_RELEASES = {"repo": "Howarddj/osxLOQ", "tag_prefix": "apps-v", "asset": "osxloq-setup.zip"}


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


_TOKEN = None


def token():
    """GITHUB_TOKEN / GH_TOKEN, else the GitHub CLI's login (as the desktop user under sudo); '' when there is none."""
    global _TOKEN
    if _TOKEN is None:
        _TOKEN = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or ""
        if not _TOKEN and shutil.which("gh"):
            cmd = ["gh", "auth", "token", "--hostname", "github.com"]
            uid = os.environ.get("SUDO_UID") or os.environ.get("PKEXEC_UID")
            env = {k: v for k, v in os.environ.items() if not k.startswith(("LD_", "PYTHON"))}
            if os.geteuid() == 0 and uid and uid != "0" and shutil.which("runuser"):
                pw = pwd.getpwuid(int(uid))
                cmd = ["runuser", "-u", pw.pw_name, "--"] + cmd; env.update(HOME=pw.pw_dir, USER=pw.pw_name)
            try:
                r = subprocess.run(cmd, capture_output=True, text=True, timeout=10, env=env)
                _TOKEN = r.stdout.strip() if r.returncode == 0 else ""
            except (OSError, subprocess.SubprocessError):
                _TOKEN = ""
    return _TOKEN


class _NoTokenAcrossHosts(urllib.request.HTTPRedirectHandler):
    """Release files redirect from the API to GitHub's storage: the token must not go along."""
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and urllib.parse.urlsplit(newurl).netloc != urllib.parse.urlsplit(req.full_url).netloc:
            new.remove_header("Authorization")
        return new


def _open(url, accept="application/vnd.github+json", timeout=20, etag=None):
    if not (url.startswith("https://") or (url.startswith("http://") and "OSXLOQ_GITHUB_API" in os.environ)):
        raise UpdateError(f"refusing a non-HTTPS URL: {url}")
    h = {"User-Agent": UA, "Accept": accept}
    if etag:
        h["If-None-Match"] = etag
    if url.startswith(API) and token():
        h["Authorization"] = "Bearer " + token()
    req = urllib.request.Request(url, headers=h)
    handlers = [_NoTokenAcrossHosts()]
    if url.startswith("https"):
        handlers.append(urllib.request.HTTPSHandler(context=_context()))
    try:
        return urllib.request.build_opener(*handlers).open(req, timeout=timeout)
    except urllib.error.HTTPError as e:
        if e.code == 304:
            raise
        if e.code in (403, 429) and e.headers.get("X-RateLimit-Remaining") == "0":
            raise UpdateError("GitHub's hourly limit for checks from this network is used up; try again later") from None
        if e.code == 404 and APP_RELEASES["repo"] in url and not token():
            raise UpdateError("the osxLOQ repository is private: log in to GitHub with the GitHub CLI "
                              "(gh auth login) so osxLOQ Setup can see its releases") from None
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


def asset_url(asset):
    """Where to download a release file: through the API (works for private repositories) when there is a token."""
    return (asset.get("url"), "application/octet-stream") if token() and asset.get("url") else (asset["browser_download_url"], None)


def asset_hash(rel, asset, tmp=None):
    """The SHA-256 GitHub publishes for an asset: its digest, else the release's SHA256SUMS. None when neither."""
    d = asset.get("digest") or ""
    if d.startswith("sha256:"):
        return d[7:]
    sums = next((a for a in rel.get("assets", []) if a["name"].upper() in ("SHA256SUMS", "SHA256SUMS.TXT")), None)
    if sums:
        with _open(asset_url(sums)[0], accept="application/octet-stream") as r:
            for line in r.read().decode("utf-8", "replace").splitlines():
                p = line.split()
                if len(p) >= 2 and p[-1].lstrip("*").split("/")[-1] == asset["name"]:
                    return p[0]
    return None


# ----------------------------------------------------------------------------------- the app
def check_app(current, cat=None):
    a = (cat or {}).get("app", APP_RELEASES)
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
    download(asset_url(asset)[0], z, want, progress)
    out = os.path.join(workdir, "unpacked")
    _unzip(z, out)
    inst = [os.path.dirname(p) for p in _walk(out) if os.path.basename(p) == "install.sh"]
    if not inst:
        raise UpdateError("the downloaded app has no install.sh")
    return min(inst, key=len)


# ----------------------------------------------------------------------------------- helpers for tools/upstream.py
def kext_info(path):
    try:
        with open(os.path.join(path, "Contents", "Info.plist"), "rb") as f:
            d = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError):
        return None
    return {"id": d.get("CFBundleIdentifier"), "version": d.get("CFBundleShortVersionString") or d.get("CFBundleVersion")}


def vstr(tag):
    m = re.search(r"\d.*$", tag or "")
    return m.group(0) if m else tag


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
