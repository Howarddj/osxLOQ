#!/usr/bin/env python3
"""Check a built Tahoe stick against the files in this osxLOQ build, and bring it up to date.

    python3 stick_update.py check  --oc STICK/EFI/OC [--tahoe TAHOE_MOUNT] [--kit OPENCORE_KIT] [--postinstall FILE] [--json]
    python3 stick_update.py update --oc STICK/EFI/OC [--tahoe TAHOE_MOUNT] [--kit OPENCORE_KIT] [--postinstall FILE] [--hfs FILE]

stick-update.sh mounts the stick's OPENCORE and TAHOE partitions (and fetches the pinned Wi-Fi kexts and Partition
Manager the build carries) and runs this. What is compared, and what `update` does about it:

  Kexts        every kext this build ships (opencore-kit/EFI-additions, plus the Realtek Wi-Fi kexts) that the stick's
               OC/Kexts has, or that its config.plist enables: version on the stick against the build's. Older or
               missing ones are replaced; a kext the stick has in a newer version is left alone.
  Tools        OC/Tools/PartMgr.efi (the Partition Manager), by content.
  Stick setup  what usb_config.py makes true for a stick (recovery listed without Space, HFS+ driver, LauncherOption
               Disabled, …) and the recovery picker name; re-applied if anything drifted. The recovery image itself
               is only checked: it is Apple's, refreshed by building the stick again.
  Post-install the osxLOQ folder on the TAHOE partition (the Post-Install app, GPU drivers, Wi-Fi kexts) against the
               post-install bundle of the build: replaced when its files differ, or when the files on the stick no
               longer match their SHA256SUMS.

Your laptop's own EFI and the installer on the stick are never touched. `update` first saves what it replaces (kexts,
PartMgr.efi, config.plist) in EFI/osxloq-update-backup-<time>.tar.gz next to OC on the stick (the last three are kept;
restore: tar -xzf FILE -C STICK/EFI) and checks again afterwards.
"""
import argparse, datetime, hashlib, json, os, plistlib, re, shutil, subprocess, sys, tarfile, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import usb_config  # noqa: E402

ci = usb_config.ci
RECOVERY_NAME = "macOS Tahoe Recovery"
APPLY = ("old", "missing")            # the states `update` acts on


def tree_hash(path):
    h = hashlib.sha256()
    if os.path.isfile(path):
        h.update(open(path, "rb").read()); return h.hexdigest()
    for root, dirs, files in os.walk(path):
        dirs.sort()
        for f in sorted(files):
            p = os.path.join(root, f)
            h.update(os.path.relpath(p, path).encode() + b"\0")
            if os.path.islink(p):
                h.update(os.readlink(p).encode())
            else:
                h.update(open(p, "rb").read())
    return h.hexdigest()


def kext_version(path):
    try:
        with open(os.path.join(path, "Contents", "Info.plist"), "rb") as f:
            p = plistlib.load(f)
        return str(p.get("CFBundleShortVersionString") or p.get("CFBundleVersion") or "?")
    except Exception:
        return "?"


def vkey(v):
    return tuple(int(x) for x in re.findall(r"\d+", v or ""))


def load_cfg(oc):
    p = ci(oc, "config.plist")
    try:
        with open(p, "rb") as f:
            return plistlib.load(f)
    except Exception:
        return {}


def kext_entry(cfg, name):
    """(listed, enabled) for a kext's Kernel -> Add entry."""
    hit = [k for k in (cfg.get("Kernel", {}).get("Add") or []) if str(k.get("BundlePath", "")).split("/")[0] == name]
    return bool(hit), any(k.get("Enabled") for k in hit)


def kit_kexts(okit):
    res = {}
    for sub in ("EFI-additions/OC/Kexts", "wifi/kexts"):
        d = os.path.join(okit, sub)
        if os.path.isdir(d):
            for k in sorted(os.listdir(d)):
                if k.endswith(".kext"):
                    res[k] = os.path.join(d, k)
    return res


def item(group, name, status, stick="", build="", note="", kind="", src=None, dest=None):
    return dict(group=group, name=name, status=status, stick=stick, build=build, note=note, kind=kind, src=src, dest=dest)


# ------------------------------------------------------------------------------------------------ check
def check_kexts(oc, okit, cfg):
    out = []
    kd = ci(oc, "Kexts") or os.path.join(oc, "Kexts")
    for name, src in kit_kexts(okit).items():
        on = ci(kd, name) if os.path.isdir(kd) else None
        listed, enabled = kext_entry(cfg, name)
        bv = kext_version(src)
        if on is None:
            if enabled:
                out.append(item("Kexts", name, "missing", "not on the stick", bv, "enabled in the stick's config.plist but the file is missing",
                                "kext", src, os.path.join(kd, name)))
            continue                      # not used on this stick
        sv = kext_version(on)
        if vkey(sv) < vkey(bv):
            out.append(item("Kexts", name, "old", sv, bv, "", "kext", src, on))
        elif vkey(sv) > vkey(bv):
            out.append(item("Kexts", name, "newer", sv, bv, "the stick has a newer version: left alone"))
        else:
            out.append(item("Kexts", name, "ok", sv, bv))
    return out


def check_tools(oc, okit):
    src = os.path.join(okit, "partmgr", "PartMgr.efi")
    tools = ci(oc, "Tools")
    on = ci(tools, "PartMgr.efi") if tools else None
    if not on:
        return []
    if not os.path.isfile(src):
        return [item("Tools", "PartMgr.efi", "skip", "on the stick", "not fetched", "the build's copy could not be fetched (offline?)")]
    same = tree_hash(on) == tree_hash(src)
    return [item("Tools", "PartMgr.efi", "ok" if same else "old", "current" if same else "older", "current", "", "partmgr", src, on)]


def stick_setup(oc, hfs_file=None):
    """What usb_config.py would change, found by running it on a copy; (lines, warnings)."""
    lines, warns = [], []
    with tempfile.TemporaryDirectory() as t:
        toc = os.path.join(t, "OC"); os.makedirs(os.path.join(toc, "Drivers"))
        shutil.copyfile(ci(oc, "config.plist"), os.path.join(toc, "config.plist"))
        d = ci(oc, "Drivers")
        for n in (os.listdir(d) if d else []):
            open(os.path.join(toc, "Drivers", n), "wb").close()
        for l in usb_config.patch(toc, hfs_file):
            (warns if l.startswith("!") else lines).append(l)
    return lines, warns


def check_setup(oc, hfs_file=None):
    out = []
    if not ci(oc, "config.plist"):
        return [item("Stick setup", "config.plist", "bad", "missing", "", f"no config.plist in {oc}")]
    lines, warns = stick_setup(oc, hfs_file)
    rec = os.path.join(os.path.dirname(os.path.dirname(oc)), "com.apple.recovery.boot")
    if not (os.path.isdir(rec) and any(f.endswith(".dmg") for f in os.listdir(rec)) and any(f.endswith(".chunklist") for f in os.listdir(rec))):
        out.append(item("Stick setup", "Recovery image", "bad", "missing", "", "no recovery image on the stick: build the stick again (Apple's image is not part of an update)"))
    else:
        out.append(item("Stick setup", "Recovery image", "ok", ", ".join(f for f in os.listdir(rec) if f.endswith(".dmg"))))
        try:
            name = open(os.path.join(rec, ".contentDetails")).read()
        except OSError:
            name = ""
        if name != RECOVERY_NAME:
            lines.append(f"picker entry named \"{RECOVERY_NAME}\"")
    if warns:                              # the only warning patch() gives: no HFS+ driver and none to add (update fetches one)
        lines.append("no HFS+ driver on the stick (an update adds OpenHfsPlus.efi from the OpenCore release)")
    if lines:
        out.append(item("Stick setup", "OpenCore settings", "old", f"{len(lines)} to fix", "", "; ".join(lines), "setup"))
    else:
        out.append(item("Stick setup", "OpenCore settings", "ok", "as a stick needs"))
    return out


def bundle_info(pi):
    """(VERSION text, SHA256SUMS bytes) of a post-install bundle, or None."""
    try:
        with tarfile.open(pi, "r:gz") as t:
            v = t.extractfile("osxLOQ/VERSION").read().decode().strip()
            s = t.extractfile("osxLOQ/SHA256SUMS").read()
        return v, s
    except Exception:
        return None


def stick_files_ok(folder):
    """True when every file listed in osxLOQ/SHA256SUMS is there and matches."""
    try:
        sums = open(os.path.join(folder, "SHA256SUMS")).read().splitlines()
    except OSError:
        return False
    for l in sums:
        m = re.match(r"^([0-9a-f]{64})\s+\*?(.+)$", l)
        if not m:
            continue
        p = os.path.join(folder, m.group(2))
        try:
            h = hashlib.sha256()
            with open(p, "rb") as f:
                for ch in iter(lambda: f.read(1 << 20), b""):
                    h.update(ch)
        except OSError:
            return False
        if h.hexdigest() != m.group(1):
            return False
    return True


def check_postinstall(tahoe, pi):
    if not tahoe:
        return [item("Post-install", "osxLOQ folder", "skip", "", "", "the stick's TAHOE partition is not mounted here")]
    folder = os.path.join(tahoe, "osxLOQ")
    info = bundle_info(pi) if pi and os.path.isfile(pi) else None
    if pi and not info:
        return [item("Post-install", "osxLOQ folder", "bad", "", "", f"{pi} is not an osxLOQ post-install bundle")]
    have = os.path.isdir(folder)
    sv = open(os.path.join(folder, "VERSION")).read().strip() if have and os.path.isfile(os.path.join(folder, "VERSION")) else ("no VERSION file" if have else "not on the stick")
    if have and not stick_files_ok(folder):
        return [item("Post-install", "osxLOQ folder", "bad" if info else "bad", sv, info[0] if info else "", "files on the stick do not match their SHA256SUMS (damaged or half-copied)"
                     + ("" if info else "; choose the post-install bundle to put it right"), "postinstall", pi if info else None, folder)]
    if not info:
        return [item("Post-install", "osxLOQ folder", "skip", sv, "no bundle chosen", "choose or download the build's post-install bundle to compare")]
    if not have:
        return [item("Post-install", "osxLOQ folder", "missing", sv, info[0], "optional: the stick works without it", "postinstall", pi, folder)]
    try:
        same = open(os.path.join(folder, "SHA256SUMS"), "rb").read() == info[1]
    except OSError:
        same = False
    return [item("Post-install", "osxLOQ folder", "ok" if same else "old", sv, info[0], "" if same else "different files (GPU drivers, Wi-Fi kexts, app)",
                 "postinstall", pi, folder)]


def check(oc, tahoe=None, okit=None, pi=None, hfs_file=None):
    cfg = load_cfg(oc)
    res = []
    if okit:
        res += check_kexts(oc, okit, cfg) + check_tools(oc, okit)
    res += check_setup(oc, hfs_file) + check_postinstall(tahoe, pi)
    return res


# ------------------------------------------------------------------------------------------------ update
def backup(oc, todo):
    efi = os.path.dirname(oc)
    name = os.path.join(efi, "osxloq-update-backup-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + ".tar.gz")
    paths = set()
    for i in todo:
        if i["kind"] in ("kext", "partmgr") and i["dest"] and os.path.exists(i["dest"]):
            paths.add(i["dest"])
        if i["kind"] == "setup":
            paths.add(ci(oc, "config.plist"))
    if not paths:
        return None
    with tarfile.open(name, "w:gz") as t:
        for p in sorted(paths):
            t.add(p, arcname=os.path.relpath(p, efi))
    olds = sorted(f for f in os.listdir(efi) if f.startswith("osxloq-update-backup-") and f.endswith(".tar.gz"))
    for f in olds[:-3]:
        os.remove(os.path.join(efi, f))
    return name


def update(oc, tahoe, okit, pi, hfs_file=None, log=print):
    items = check(oc, tahoe, okit, pi, hfs_file)
    todo = [i for i in items if i["status"] in APPLY or (i["status"] == "bad" and i["kind"] in ("postinstall",))]
    todo = [i for i in todo if i["kind"] and (i["src"] or i["kind"] == "setup")]
    if not todo:
        log("✓ nothing to update"); return items
    bk = backup(oc, todo)
    if bk:
        log(f"✓ saved what changes: {bk}  (restore: tar -xzf {bk} -C {os.path.dirname(oc)})")
    for i in todo:
        k = i["kind"]
        if k == "kext":
            shutil.rmtree(i["dest"], ignore_errors=True); os.makedirs(os.path.dirname(i["dest"]), exist_ok=True)
            shutil.copytree(i["src"], i["dest"], symlinks=True)
            log(f"✓ {i['name']}: {i['stick']} → {i['build']}")
        elif k == "partmgr":
            shutil.copyfile(i["src"], i["dest"]); log("✓ PartMgr.efi (Partition Manager) replaced")
        elif k == "setup":
            for l in usb_config.patch(oc, hfs_file):
                log("✓ stick setup: " + l) if not l.startswith("!") else log("! " + l.lstrip("! "))
            rec = os.path.join(os.path.dirname(os.path.dirname(oc)), "com.apple.recovery.boot")
            if os.path.isdir(rec) and (not os.path.isfile(os.path.join(rec, ".contentDetails")) or open(os.path.join(rec, ".contentDetails")).read() != RECOVERY_NAME):
                open(os.path.join(rec, ".contentDetails"), "w").write(RECOVERY_NAME); log(f"✓ stick setup: picker entry named \"{RECOVERY_NAME}\"")
        elif k == "postinstall":
            put = os.path.join(os.path.dirname(os.path.abspath(__file__)), "put-postinstall.sh")
            r = subprocess.run(["bash", put, i["src"], tahoe], capture_output=True, text=True)
            (log("✓ " + r.stdout.strip().lstrip("✓ ")) if r.returncode == 0 else log("✗ post-install not updated: " + (r.stdout + r.stderr).strip()))
            if r.returncode:
                raise SystemExit(1)
    return check(oc, tahoe, okit, pi, hfs_file)


# ------------------------------------------------------------------------------------------------ output
MARK = {"ok": "✓", "old": "!", "missing": "!", "bad": "✗", "newer": "✓", "skip": "·"}


def show(items, log=print):
    for i in items:
        b = f" → {i['build']}" if i["status"] in ("old", "missing") and i["build"] else ""
        txt = {"ok": "up to date", "old": "out of date", "missing": "missing", "bad": "problem", "newer": "newer than the build", "skip": "not compared"}[i["status"]]
        log(f"{MARK[i['status']]} [{i['group']}] {i['name']}: {i['stick']}{b} — {txt}" + (f" ({i['note']})" if i["note"] else ""))
    n = sum(1 for i in items if i["status"] in APPLY or (i["status"] == "bad" and i["kind"]))
    log(("! " + str(n) + " item(s) can be updated") if n else "✓ the stick is up to date")
    return n


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["check", "update"])
    ap.add_argument("--oc", required=True, help="the stick's EFI/OC folder")
    ap.add_argument("--tahoe", help="the stick's mounted TAHOE partition")
    ap.add_argument("--kit", help="the opencore kit folder (EFI-additions, wifi/kexts, partmgr/PartMgr.efi)")
    ap.add_argument("--postinstall", help="osxLOQ-postinstall.tar.gz to compare with / put on the stick")
    ap.add_argument("--hfs", help="OpenHfsPlus.efi to add if the stick has no HFS+ driver")
    ap.add_argument("--json", action="store_true", help="also print the result as one STICKJSON line")
    ap.add_argument("--exit-code", action="store_true", help="check: exit 1 when something can be updated")
    a = ap.parse_args(argv)
    if not ci(a.oc, "config.plist"):
        print(f"✗ no config.plist in {a.oc}"); return 2
    if a.mode == "check":
        items = check(a.oc, a.tahoe, a.kit, a.postinstall, a.hfs)
    else:
        try:
            items = update(a.oc, a.tahoe, a.kit, a.postinstall, a.hfs)
        except SystemExit as e:
            return int(e.code or 1)
    n = show(items)
    if a.json:
        print("STICKJSON " + json.dumps([{k: v for k, v in i.items() if k not in ("src", "dest")} for i in items]))
    if a.mode == "update":
        return 1 if any(i["status"] in APPLY for i in items) else 0
    return 1 if a.exit_code and n else 0


if __name__ == "__main__":
    sys.exit(main())
