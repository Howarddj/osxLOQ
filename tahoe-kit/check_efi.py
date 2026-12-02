#!/usr/bin/env python3
"""Is an OpenCore EFI ready to boot the macOS Tahoe installer on this laptop (Ryzen 7840HS + Radeon 780M)?

    python3 check_efi.py /path/to/EFI [--cores N] [--quiet]

The Tahoe USB stick boots a copy of this EFI's OC folder, so whatever it lacks, the stick lacks. Each line printed is
"ok|warn|bad<TAB>message"; exit status 1 if any line is bad. The osxLOQ Setup app and make-tahoe-usb.sh use it; the
OpenCore kit (opencore-kit/install-into-efi.sh, or osxLOQ Setup's OpenCore steps) produces an EFI that passes.

bad  (the stick won't start the installer on this AMD laptop):
     no OC/OpenCore.efi or config.plist; config.plist unreadable; on an AMD CPU no enabled AMD_Vanilla kernel patches,
     or their cpuid_cores_per_package value is not this CPU's physical core count; Lilu or VirtualSMC not enabled;
     an enabled Kernel -> Add entry whose kext files are not in OC/Kexts (OpenCore stops on it)
warn (boots the installer, but the drivers or Wi-Fi after it need this):
     SecureBootModel not Disabled; csr-active-config not relaxed (osxLOQ uses 7F0A0000); ProvideCurrentCpuInfo off;
     no SSDT-EC; PhxBringup.kext or AMFIPass.kext absent (the GPU drivers); a Realtek rtw89 card but no AirPort_RTW89
"""
import os, plistlib, re, subprocess, sys

RTW89 = {"b851", "8852", "a85a", "b852", "b85b", "b520", "c852", "8922", "892b", "892d", "882d", "895d"}
GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"


def ci(folder, name):
    try:
        for e in os.listdir(folder):
            if e.lower() == name.lower():
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def cpu():
    try:
        t = open(os.environ.get("CHECK_EFI_CPUINFO", "/proc/cpuinfo")).read()
    except OSError:
        return "", None
    v = re.search(r"^vendor_id\s*:\s*(\S+)", t, re.M)
    c = re.search(r"^cpu cores\s*:\s*(\d+)", t, re.M)
    return (v.group(1) if v else ""), (int(c.group(1)) if c else None)


def rtw89_card():
    try:
        out = subprocess.run(["lspci", "-nn"], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return None
    for l in out.splitlines():
        m = re.search(r"\[10ec:([0-9a-f]{4})\]", l.lower())
        if "network controller" in l.lower() and m and m.group(1) in RTW89:
            return "10ec:" + m.group(1)
    return None


# Intel Macs macOS 26 boots on: boot.efi stops other models with the prohibited sign, before any verbose text
TAHOE_MODELS = {"iMac20,1", "iMac20,2", "MacPro7,1", "MacBookPro16,1", "MacBookPro16,2", "MacBookPro16,4"}
TAHOE_KERNEL = (25, 0, 0)   # Darwin 25 = macOS 26


def kver(s):
    try:
        return tuple(int(x) for x in (s or "").split(".")[:3])
    except ValueError:
        return None


def applies(p, k=TAHOE_KERNEL):
    lo, hi = kver(p.get("MinKernel")), kver(p.get("MaxKernel"))
    return (not lo or lo <= k) and (not hi or k <= hi + (99,) * (3 - len(hi)))


def check(efi, cores=None):
    res = []
    add = lambda lvl, msg: res.append((lvl, msg))
    oc = ci(efi, "OC") if efi else None
    if not oc or not ci(oc, "OpenCore.efi"):
        add("bad", "no OC/OpenCore.efi in this folder"); return res
    cfgp = ci(oc, "config.plist")
    if not cfgp:
        add("bad", "no OC/config.plist"); return res
    try:
        cfg = plistlib.load(open(cfgp, "rb"))
    except PermissionError:
        add("warn", "config.plist is root-only here; it is checked again when the stick is built"); return res
    except Exception as e:
        add("bad", f"config.plist does not parse: {e}"); return res
    kexts = ci(oc, "Kexts") or os.path.join(oc, "Kexts")
    kadd = cfg.get("Kernel", {}).get("Add", []) or []
    on = {e.get("BundlePath"): bool(e.get("Enabled")) for e in kadd}

    vendor, ncores = cpu()
    ncores = cores or ncores
    patches = [p for p in cfg.get("Kernel", {}).get("Patch", []) or [] if p.get("Enabled")]
    if vendor == "AuthenticAMD" or not vendor:
        core_p = [p for p in patches if "cpuid_cores_per_package" in str(p.get("Comment", ""))]
        family = [p for p in patches if "_cpuid_set_cpufamily" in str(p.get("Comment", ""))]
        if not core_p or not family:
            add("bad", "no AMD_Vanilla kernel patches: macOS stops early on an AMD CPU (run the OpenCore step first)")
        elif not [p for p in core_p if applies(p)] or not [p for p in family if applies(p)]:
            add("bad", "the AMD_Vanilla patches stop at MaxKernel " + max((p.get("MaxKernel") or "?") for p in core_p)
                + ": none applies to macOS 26 (Darwin 25); update them (run the OpenCore step with this kit)")
        else:
            vals = {bytes(p.get("Replace", b"\0\0"))[1] for p in core_p if len(bytes(p.get("Replace", b""))) > 1}
            if ncores and vals != {ncores}:
                add("bad", f"AMD patches set {sorted(vals)} cores; this CPU has {ncores} (cpuid_cores_per_package)")
            else:
                add("ok", f"AMD_Vanilla kernel patches ({len(patches)} enabled), core count {sorted(vals)[0] if vals else '?'}")
        if not cfg.get("Kernel", {}).get("Quirks", {}).get("ProvideCurrentCpuInfo"):
            add("warn", "Kernel -> Quirks -> ProvideCurrentCpuInfo is off (AMD needs it on macOS 13+)")
    bq = cfg.get("Booter", {}).get("Quirks", {})
    if bq.get("DevirtualiseMmio"):
        add("bad", "Booter -> Quirks -> DevirtualiseMmio is on: on this laptop macOS panics with a page fault 0.37 s into "
                   "boot (it unmaps the flash the firmware's NVRAM code uses). The OpenCore step's Tahoe fixes switch it off")
    mlb = str(cfg.get("PlatformInfo", {}).get("Generic", {}).get("MLB", ""))
    if re.fullmatch(r"[A-Z]{0,3}0{6,}[0-9]?", mlb.upper()) or not mlb:
        add("warn", f"the board serial (MLB) is a placeholder ({mlb or 'empty'}): macOS boots, but Apple services "
                    "(iCloud, iMessage) won't. The OpenCore step's Tahoe fixes generate real ones")
    model = cfg.get("PlatformInfo", {}).get("Generic", {}).get("SystemProductName", "")
    if model in TAHOE_MODELS:
        add("ok", f"SMBIOS {model}: macOS 26 boots on it")
    else:
        add("bad", f"SMBIOS {model or 'unset'}: macOS 26 refuses it (the prohibited sign, with no verbose text). Use "
                   "MacBookPro16,1 (osxLOQ's choice), with new serial numbers from GenSMBIOS")
    for k in ("Lilu.kext", "VirtualSMC.kext"):
        add("ok" if on.get(k) else "bad", f"{k} {'enabled' if on.get(k) else 'missing or disabled in Kernel -> Add'}")
    missing = []
    for e in kadd:
        if not e.get("Enabled"):
            continue
        b = os.path.join(kexts, e.get("BundlePath", ""))
        for rel in (e.get("PlistPath"), e.get("ExecutablePath")):
            if rel and not os.path.isfile(os.path.join(b, rel)):
                missing.append(e.get("BundlePath")); break
    if missing:
        add("bad", "enabled kexts missing from OC/Kexts (OpenCore stops): " + ", ".join(sorted(set(missing))))
    else:
        add("ok", f"{sum(on.values())} enabled kexts, all present in OC/Kexts")

    sbm = cfg.get("Misc", {}).get("Security", {}).get("SecureBootModel")
    add("ok" if sbm == "Disabled" else "warn", f"SecureBootModel {sbm or 'unset'}" + ("" if sbm == "Disabled" else " (osxLOQ uses Disabled)"))
    nv = cfg.get("NVRAM", {}).get("Add", {}).get(GUID, {})
    csr = bytes(nv.get("csr-active-config", b"")).hex().upper()
    add("ok" if csr in ("7F0A0000", "7F080000", "430A0000", "FF0F0000", "EF0F0000") else "warn",
        f"csr-active-config {csr or 'unset'}" + ("" if csr == "7F0A0000" else " (osxLOQ uses 7F0A0000; prime-select sets it)"))
    acpi = [a.get("Path", "") for a in cfg.get("ACPI", {}).get("Add", []) or [] if a.get("Enabled")]
    ec = [a for a in acpi if a.upper().startswith("SSDT-EC")]
    add("ok" if ec else "warn", "SSDT-EC enabled" if ec else "no SSDT-EC in ACPI -> Add (the ACPI step makes it)")
    osi = [p for p in cfg.get("ACPI", {}).get("Patch", []) or [] if p.get("Enabled")
           and bytes(p.get("Find", b"")) == b"_OSI" and bytes(p.get("Replace", b"")) == b"XOSI"]
    xosi = any(x.upper() == "SSDT-XOSI.AML" for x in acpi)
    if xosi and not osi:
        add("warn", "SSDT-XOSI is enabled without the _OSI -> XOSI rename: it does nothing, and the trackpad stays off "
                    "(the OpenCore step adds the rename)")
    elif osi and not xosi:
        add("bad", "_OSI -> XOSI rename without SSDT-XOSI: every _OSI call in the firmware fails")
    for k, why in (("PhxBringup.kext", "the Radeon 780M driver (nullarc) needs it"),
                   ("AMFIPass.kext", "nullarc and the Wi-Fi driver need it")):
        if k in on:
            add("ok", f"{k} present ({'enabled' if on[k] else 'off: the stick keeps it off anyway'})")
        else:
            add("warn", f"no {k}: {why}")
    drv = ci(oc, "Drivers")
    if not (drv and (ci(drv, "OpenHfsPlus.efi") or ci(drv, "HfsPlus.efi"))):
        add("ok", "no HFS+ driver in OC/Drivers: the stick gets OpenHfsPlus.efi (Apple's recovery image is HFS+)")
    card = rtw89_card()
    if card:
        add("ok" if on.get("AirPort_RTW89.kext") else "warn",
            f"Realtek Wi-Fi {card}: " + ("AirPort_RTW89 enabled" if on.get("AirPort_RTW89.kext")
                                         else "no AirPort_RTW89 (the OpenCore step or osxLOQ Post-Install adds it)"))
    return res


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    cores = None
    if "--cores" in sys.argv:
        cores = int(sys.argv[sys.argv.index("--cores") + 1]); args = [a for a in args if a != str(cores)]
    if not args:
        print(__doc__); return 2
    res = check(args[0], cores)
    for lvl, msg in res:
        if "--quiet" not in sys.argv or lvl != "ok":
            print(f"{lvl}\t{msg}")
    return 1 if any(l == "bad" for l, _ in res) else 0


if __name__ == "__main__":
    sys.exit(main())
