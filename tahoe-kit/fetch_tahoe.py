#!/usr/bin/env python3
"""Find and download Apple's full macOS Tahoe installer (InstallAssistant.pkg) from Apple's
software-update catalog — the same source gibMacOS and `softwareupdate --fetch-full-installer` use.

  python3 fetch_tahoe.py --list                       # show every Tahoe full installer Apple still serves
  python3 fetch_tahoe.py --version 26.6.2 --out DIR   # download that one (resumable)

Only Python's standard library is used. Downloads come straight from swcdn.apple.com.
"""
import os, sys

# Launched from Steam, umu/Proton or a Flatpak, LD_LIBRARY_PATH points at their own (older) libraries,
# and pyexpat (needed by plistlib) then fails with "undefined symbol: XML_GetCurrentByteIndex64".
# The dynamic loader has already read the variable, so restart once with it removed.
_BAD_ENV = ("LD_LIBRARY_PATH", "LD_PRELOAD", "PYTHONHOME", "PYTHONPATH")
if __name__ == "__main__" and any(os.environ.get(k) for k in _BAD_ENV) and not os.environ.get("_TAHOE_CLEAN_ENV"):
    _env = {k: v for k, v in os.environ.items() if k not in _BAD_ENV}
    _env["_TAHOE_CLEAN_ENV"] = "1"
    os.execve(sys.executable, sys.orig_argv, _env)

import argparse, re, time, plistlib, urllib.request

CATALOGS = [
    "https://swscan.apple.com/content/catalogs/others/index-26-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
    "https://swscan.apple.com/content/catalogs/others/index-15-14-13-12-10.16-10.15-10.14-10.13-10.12-10.11-10.10-10.9-mountainlion-lion-snowleopard-leopard.merged-1.sucatalog",
]
UA = {"User-Agent": "Software%20Update (unknown version) CFNetwork/807.0.1 Darwin/16.0.0 (x86_64)"}


def get(url, **hdr):
    return urllib.request.urlopen(urllib.request.Request(url, headers={**UA, **hdr}), timeout=60)


def vkey(v):
    return tuple(int(x) if x.isdigit() else 0 for x in v.split("."))


def installers(catalog_urls=CATALOGS):
    cat, last = None, None
    for u in catalog_urls:
        try:
            cat = plistlib.loads(get(u).read()); break
        except Exception as e:  # try the next catalog
            last = e
    if cat is None:
        sys.exit(f"could not read Apple's catalog: {last}")
    found = {}
    for pid, prod in cat.get("Products", {}).items():
        pkg = next((p for p in prod.get("Packages", []) if p.get("URL", "").endswith("InstallAssistant.pkg")), None)
        if not pkg:
            continue
        dists = prod.get("Distributions", {})
        durl = dists.get("English") or dists.get("en") or next(iter(dists.values()), None)
        if not durl:
            continue
        try:
            dist = get(durl).read().decode("utf-8", "replace")
        except Exception:
            continue
        ver = re.search(r"<key>VERSION</key>\s*<string>([^<]+)</string>", dist)
        build = re.search(r"<key>BUILD</key>\s*<string>([^<]+)</string>", dist)
        if not ver or not ver.group(1).startswith("26."):
            continue
        found[pid] = dict(version=ver.group(1), build=build.group(1) if build else "?",
                          url=pkg["URL"], size=int(pkg.get("Size", 0)), posted=str(prod.get("PostDate", ""))[:10])
    return sorted(found.values(), key=lambda d: (vkey(d["version"]), d["posted"]))


def pick(items, want):
    exact = [i for i in items if i["version"] == want]
    if exact:
        return exact[-1]
    pref = [i for i in items if i["version"].startswith(want + ".")]
    return pref[-1] if pref else None


def download(item, outdir):
    os.makedirs(outdir, exist_ok=True)
    dest = os.path.join(outdir, "InstallAssistant.pkg")
    part = dest + ".part"
    if os.path.exists(dest) and os.path.getsize(dest) == item["size"]:
        print(f"already downloaded: {dest}"); return dest
    have = os.path.getsize(part) if os.path.exists(part) else 0
    hdr = {"Range": f"bytes={have}-"} if have else {}
    with get(item["url"], **hdr) as r, open(part, "ab" if have and r.status == 206 else "wb") as f:
        if r.status != 206:
            have = 0
        done, t0, last = have, time.time(), 0
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk); done += len(chunk)
            if time.time() - last > 2:
                last = time.time(); rate = (done - have) / max(1, last - t0) / 1e6
                print(f"\r  {done/1e9:6.2f} / {item['size']/1e9:.2f} GB  {rate:5.1f} MB/s", end="", flush=True)
    print()
    got = os.path.getsize(part)
    if item["size"] and got != item["size"]:
        sys.exit(f"incomplete download ({got} of {item['size']} bytes) — run the same command again to resume")
    os.replace(part, dest)
    with open(os.path.join(outdir, "InstallAssistant.txt"), "w") as f:
        f.write(f"macOS Tahoe {item['version']} ({item['build']})\n{item['url']}\n")
    print(f"saved {dest}")
    return dest


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--list", action="store_true", help="list available Tahoe full installers")
    ap.add_argument("--version", default="26.6.2", help="exact (26.6.2) or prefix (26.6 = newest 26.6.x)")
    ap.add_argument("--out", default=".", help="folder to save InstallAssistant.pkg in")
    a = ap.parse_args()
    items = installers()
    if a.list or not items:
        for i in items:
            print(f"{i['version']:10} {i['build']:9} {i['size']/1e9:5.1f} GB  posted {i['posted']}")
        if not items:
            sys.exit("Apple's catalog lists no Tahoe full installers")
        return
    it = pick(items, a.version)
    if not it:
        sys.exit(f"Tahoe {a.version} is not in Apple's catalog any more. Available: "
                 + ", ".join(i["version"] for i in items))
    print(f"macOS Tahoe {it['version']} ({it['build']}), {it['size']/1e9:.1f} GB")
    download(it, a.out)


if __name__ == "__main__":
    main()
