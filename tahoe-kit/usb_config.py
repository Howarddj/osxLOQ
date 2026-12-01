#!/usr/bin/env python3
"""Make a copy of an OpenCore OC folder fit to boot Apple's recovery from the Tahoe USB stick (the stick only).

    python3 usb_config.py STICK/EFI/OC [--hfs OpenHfsPlus.efi]

make-tahoe-usb.sh runs it on the stick's copy; fix-stick.sh runs it on a stick that is already built. Changes, each
only if needed, printed one per line:
  - boot-args += -v -phxbringupoff, and boot-args deleted from NVRAM on each boot so these take effect
  - PhxBringup.kext off (nullarc waits until macOS is installed)
  - Misc -> Boot -> HideAuxiliary false: recovery is an "auxiliary" entry, hidden unless you press Space otherwise
  - Misc -> Security -> ScanPolicy 0: the recovery image sits on the stick's FAT (ESP-type) partition, on USB; a
    restrictive policy (OpenCore's Sample.plist has 17760515) does not scan either
  - Misc -> Security -> DmgLoading "Signed" when it is "Disabled": the recovery image is a DMG
  - an HFS+ driver: Apple's recovery image is HFS+, and OpenCore lists it only with one loaded. If OC/Drivers has none
    (OpenHfsPlus.efi or HfsPlus.efi), --hfs is copied there; the driver gets a UEFI -> Drivers entry, switched on
  - UEFI -> ConnectDrivers true (drivers are connected so the file systems appear)
  - Misc -> Boot -> LauncherOption Disabled: with Full or Short, OpenCore started from the stick rewrites the
    firmware's "OpenCore" boot option to point at the stick; once the stick is out the firmware drops that option and
    the internal OpenCore no longer boots (the stick is chosen from the firmware's boot menu, F12, instead)
"""
import os, plistlib, shutil, sys

GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
HFS = ("OpenHfsPlus.efi", "HfsPlus.efi", "HFSPlus.efi", "HfsPlusLegacy.efi")


def ci(folder, name):
    try:
        for e in os.listdir(folder):
            if e.lower() == name.lower():
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def hfs_driver(oc):
    d = ci(oc, "Drivers")
    for n in HFS:
        if d and ci(d, n):
            return os.path.basename(ci(d, n))
    return None


def patch(oc, hfs_file=None):
    cfgp = ci(oc, "config.plist")
    c = plistlib.load(open(cfgp, "rb"))
    out = []

    g = c.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault(GUID, {})
    args = str(g.get("boot-args", "")).split()
    add = [a for a in ("-v", "-phxbringupoff") if a not in args]
    if add:
        g["boot-args"] = " ".join(args + add); out.append("boot-args += " + " ".join(add))
    d = c["NVRAM"].setdefault("Delete", {}).setdefault(GUID, [])
    if "boot-args" not in d:
        d.append("boot-args"); out.append("NVRAM -> Delete: boot-args (so the stick's boot-args are used)")
    for k in c.get("Kernel", {}).get("Add", []) or []:
        if k.get("BundlePath") == "PhxBringup.kext" and k.get("Enabled"):
            k["Enabled"] = False; out.append("PhxBringup.kext off while installing")

    boot = c.setdefault("Misc", {}).setdefault("Boot", {})
    if boot.get("HideAuxiliary", False) is not False:
        boot["HideAuxiliary"] = False; out.append("HideAuxiliary false: the recovery entry shows without pressing Space")
    if boot.get("LauncherOption", "Disabled") not in ("Disabled", "System"):
        out.append(f"LauncherOption {boot['LauncherOption']} -> Disabled: the stick leaves your OpenCore boot option alone")
        boot["LauncherOption"] = "Disabled"
    sec = c["Misc"].setdefault("Security", {})
    if sec.get("ScanPolicy", 0) != 0:
        out.append(f"ScanPolicy {sec.get('ScanPolicy')} -> 0: OpenCore scans the stick's FAT partition on USB"); sec["ScanPolicy"] = 0
    if sec.get("DmgLoading") == "Disabled":
        sec["DmgLoading"] = "Signed"; out.append("DmgLoading Disabled -> Signed: the recovery image is a DMG")

    uefi = c.setdefault("UEFI", {})
    if not uefi.get("ConnectDrivers", False):
        uefi["ConnectDrivers"] = True; out.append("UEFI -> ConnectDrivers true")
    have = hfs_driver(oc)
    if not have and hfs_file:
        os.makedirs(os.path.join(oc, "Drivers"), exist_ok=True)
        shutil.copyfile(hfs_file, os.path.join(ci(oc, "Drivers") or os.path.join(oc, "Drivers"), "OpenHfsPlus.efi"))
        have = "OpenHfsPlus.efi"; out.append("OC/Drivers += OpenHfsPlus.efi (Apple's recovery image is HFS+)")
    if have:
        drv = uefi.setdefault("Drivers", [])
        names = [(e.get("Path") if isinstance(e, dict) else str(e).lstrip("#")) for e in drv]
        if have in names:
            i = names.index(have); e = drv[i]
            if isinstance(e, dict) and not e.get("Enabled"):
                e["Enabled"] = True; out.append(f"UEFI -> Drivers: {have} switched on")
            elif isinstance(e, str) and e.startswith("#"):
                drv[i] = have; out.append(f"UEFI -> Drivers: {have} switched on")
        else:
            dicts = [e for e in drv if isinstance(e, dict)]
            if dicts or not drv:                                       # OpenCore 0.7.3+ entries are dicts
                # same keys as the config's own entries (OpenCore adds keys over time, e.g. HideVerbose in 1.0.x)
                e = {k: ("" if isinstance(v, str) else False if isinstance(v, bool) else v) for k, v in (dicts[0] if dicts else {}).items()}
                e.update({"Arguments": "", "Comment": "HFS+ (Apple's recovery image)", "Enabled": True, "LoadEarly": False, "Path": have})
                drv.append(e)
            else:
                drv.append(have)
            out.append(f"UEFI -> Drivers += {have}")
        # an enabled HFS+ entry whose file is not on the stick (Sample.plist lists HfsPlus.efi) only makes OpenCore complain
        dfolder = ci(oc, "Drivers")
        for e in drv:
            path = e.get("Path") if isinstance(e, dict) else None
            if path in HFS and path != have and isinstance(e, dict) and e.get("Enabled") and not (dfolder and ci(dfolder, path)):
                e["Enabled"] = False; out.append(f"UEFI -> Drivers: {path} off (not in OC/Drivers; {have} is)")
    else:
        out.append("! no HFS+ driver in OC/Drivers and none given: OpenCore won't list the recovery image")

    plistlib.dump(c, open(cfgp, "wb"))
    return out


def main():
    a = sys.argv[1:]
    if not a or a[0].startswith("-"):
        print(__doc__); return 2
    hfs = a[a.index("--hfs") + 1] if "--hfs" in a else None
    oc = a[0]
    if not ci(oc, "config.plist"):
        print(f"✗ no config.plist in {oc}"); return 1
    for line in patch(oc, hfs):
        print("  " + line)
    return 1 if not hfs_driver(oc) else 0


if __name__ == "__main__":
    sys.exit(main())
