#!/usr/bin/env python3
"""Wire this kit's kexts, SSDTs and AMD patches into an OpenCore config.plist (Ryzen 7040 laptop, Tahoe).

  python3 update_config.py /path/to/EFI [--cores 8] [--intel-wifi auto|yes|no] [--realtek-wifi auto|yes|no] [--dry-run]

Changes (a timestamped backup of config.plist is written first):
  Kernel -> Add     rebuilt like ProperTree's OC Snapshot: every kext in EFI/OC/Kexts gets an entry,
                    in load order (Lilu first, plugins before their parents' dependants), with the
                    right ExecutablePath. Kexts you have that this kit doesn't know are kept as they were.
                    WhateverGreen / NootedRed / NootRX entries are disabled.
  ACPI -> Add       one enabled entry per .aml in EFI/OC/ACPI (existing entries keep their state).
  Kernel -> Patch   AMD_Vanilla patches (amd/patches.plist) replace any older copies; the four
                    cpuid_cores_per_package patches get your physical core count.
  Kernel -> Emulate DummyPowerManagement = true; Kernel -> Quirks ProvideCurrentCpuInfo = true
                    (both required by the AMD patches).
  NVRAM / Misc      nullarc's settings: boot-args + keepsyms=1 revpatch=cpuname,sbvmm amfi=0x80
                    amfi_get_out_of_my_way=0x1 -amfipassbeta phxdebug=1, csr-active-config 7F0A0000 (nullarc 0x087F + NullMoth 0x0A43),
                    both in NVRAM -> Delete, SecureBootModel Disabled. Skip with --no-nullarc.
  Realtek Wi-Fi     (--realtek-wifi, auto = an rtw89 card on lspci, e.g. RTL8852BE 10ec:b852) AirPort_RTW89's own
                    config changes (wifi/rtw89_configure.py, vendored from its v0.7.1 installer): OwlyAirLinkBridge,
                    IOSkywalkFamily, IO80211FamilyLegacy, AMFIPass, AirPort_RTW89 and its front right after Lilu,
                    Kernel -> Block of Apple's IOSkywalkFamily, boot-arg -broadtekp2poff. "no" switches them off again.
                    The kexts come from wifi/fetch-realtek-wifi.sh (install-into-efi.sh runs it).
  Misc -> Tools     "Partition Manager" (PartMgr.efi from github.com/Howarddj/opencore-partmgr, copied to EFI/OC/Tools
                    by install-into-efi.sh), with
                    RealPath + TextMode. --no-partmgr switches the entry off.
Everything else in the config is left alone; a list of settings that differ from the tested
reference config is printed at the end so you can review them.
"""
import argparse, datetime, os, plistlib, re, shutil, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "wifi"))
import rtw89_configure  # noqa: E402  (AirPort_RTW89 v0.7.1's efi/configure.py, unchanged)

# PCI device IDs (vendor 10ec) AirPort_RTW89 0.7.1 matches (its IOPCIMatch): RTL8851BE b851, RTL8852AE 8852/a85a,
# RTL8852BE b852/b85b, RTL8852BTE b520, RTL8852CE c852, RTL8922AE 8922/892b/892d/882d/895d
RTW89_IDS = {"b851", "8852", "a85a", "b852", "b85b", "b520", "c852", "8922", "892b", "892d", "882d", "895d"}
RTW89_KEXTS = ["OwlyAirLinkBridge.kext", "IOSkywalkFamily.kext", "IO80211FamilyLegacy.kext", "AirPort_RTW89.kext"]

# (BundlePath, enabled-by-default, MinKernel, comment). Order = load order.
ORDER = [
    ("Lilu.kext", True, "", "Patching engine"),
    ("VirtualSMC.kext", True, "", "SMC emulator"),
    ("SMCBatteryManager.kext", True, "", "Battery"),
    ("ECEnabler.kext", True, "", "Battery: 16-bit+ EC field reads"),
    ("RestrictEvents.kext", True, "", "CPU name, Tahoe OTA updates (revpatch=cpuname,sbvmm)"),
    ("ForgedInvariant.kext", True, "", "TSC sync on AMD"),
    ("AMFIPass.kext", True, "20.0.0", "AMFI relaxed for nullarc (-amfipassbeta)"),
    ("VoodooI2C.kext/Contents/PlugIns/VoodooGPIO.kext", True, "", "I2C trackpad: GPIO"),
    ("VoodooI2C.kext/Contents/PlugIns/VoodooI2CServices.kext", True, "", "I2C trackpad: services"),
    ("VoodooI2C.kext/Contents/PlugIns/VoodooInput.kext", True, "", "I2C trackpad: input (the one copy loaded)"),
    ("VoodooI2C.kext", True, "", "I2C controller (AMDI0010)"),
    ("VoodooI2CHID.kext", True, "", "I2C HID trackpad"),
    ("VoodooPS2Controller.kext", True, "", "PS/2 keyboard"),
    ("VoodooPS2Controller.kext/Contents/PlugIns/VoodooPS2Keyboard.kext", True, "", "PS/2 keyboard"),
    ("VoodooPS2Controller.kext/Contents/PlugIns/VoodooPS2Trackpad.kext", False, "", "PS/2 trackpad (off: trackpad is I2C)"),
    ("VoodooPS2Controller.kext/Contents/PlugIns/VoodooPS2Mouse.kext", False, "", "PS/2 mouse (off)"),
    ("VoodooPS2Controller.kext/Contents/PlugIns/VoodooInput.kext", False, "", "duplicate VoodooInput (off: VoodooI2C's is used)"),
    ("NVMeFix.kext", True, "", "NVMe power management"),
    ("BrightnessKeys.kext", False, "", "Brightness keys (off: no backlight control in nullarc yet)"),
    ("USBToolBox.kext", True, "", "USB mapping"),
    ("UTBDefault.kext", True, "", "All USB ports until you make UTBMap.kext (then disable this)"),
    ("UTBMap.kext", True, "", "Your USB map"),
    ("itlwm.kext", None, "", "Intel Wi-Fi (use with HeliPort)"),
    ("BlueToolFixup.kext", None, "21.0.0", "Bluetooth on Monterey+"),
    ("IntelBluetoothFirmware.kext", None, "", "Intel Bluetooth firmware"),
    ("IntelBTPatcher.kext", None, "", "Intel Bluetooth fix"),
    ("PhxBringup.kext", True, "25.0.0", "nullarc Radeon 780M bring-up (phxdebug=1)"),
]
DISABLE = {"WhateverGreen.kext", "NootedRed.kext", "NootRX.kext"}
CORES_RE = "Force cpuid_cores_per_package"
KIT_SSDTS = {"SSDT-EC", "SSDT-USBX", "SSDT-CPUR", "SSDT-ALS0"}   # what acpi/gen_ssdts.py makes
GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"

# Settings from the tested reference (nullarc hardware/Sample.plist): reported, not changed.
REFERENCE = {
    # DevirtualiseMmio and SetupVirtualMap stay off: on the Lenovo LOQ (7840HS) DevirtualiseMmio unmaps the flash the
    # firmware's NVRAM runtime code uses (0xFFF8xxxx), and macOS panics with a page fault when Lilu first reads NVRAM
    ("Booter", "Quirks", "AvoidRuntimeDefrag"): True, ("Booter", "Quirks", "DevirtualiseMmio"): False,
    ("Booter", "Quirks", "EnableSafeModeSlide"): True, ("Booter", "Quirks", "EnableWriteUnprotector"): False,
    ("Booter", "Quirks", "ProvideCustomSlide"): True, ("Booter", "Quirks", "RebuildAppleMemoryMap"): True,
    ("Booter", "Quirks", "SetupVirtualMap"): False, ("Booter", "Quirks", "SyncRuntimePermissions"): True,
    ("Booter", "Quirks", "ResizeAppleGpuBars"): -1,
    ("Kernel", "Quirks", "DisableLinkeditJettison"): True, ("Kernel", "Quirks", "PanicNoKextDump"): True,
    ("Kernel", "Quirks", "LapicKernelPanic"): True, ("Kernel", "Quirks", "XhciPortLimit"): False,
    ("Kernel", "Quirks", "AppleXcpmCfgLock"): False, ("Kernel", "Quirks", "AppleCpuPmCfgLock"): False,
    ("Misc", "Security", "SecureBootModel"): "Disabled", ("Misc", "Security", "Vault"): "Optional",
    ("Misc", "Security", "ScanPolicy"): 0,
    ("PlatformInfo", "Generic", "SystemProductName"): "MacBookPro16,1",
    ("UEFI", "Quirks", "ReleaseUsbOwnership"): True, ("UEFI", "Quirks", "RequestBootVarRouting"): True,
    ("UEFI", "ConnectDrivers"): True,
}


def kext_entry(kexts_dir, bundle, enabled, minkernel, comment):
    info = os.path.join(kexts_dir, bundle, "Contents", "Info.plist")
    exe = ""
    with open(info, "rb") as f:
        name = plistlib.load(f).get("CFBundleExecutable")
    if name and os.path.exists(os.path.join(kexts_dir, bundle, "Contents", "MacOS", name)):
        exe = f"Contents/MacOS/{name}"
    return {"Arch": "Any", "BundlePath": bundle, "Comment": comment, "Enabled": bool(enabled),
            "ExecutablePath": exe, "MaxKernel": "", "MinKernel": minkernel, "PlistPath": "Contents/Info.plist"}


def intel_wifi():
    try:
        out = subprocess.run(["lspci", "-nn"], capture_output=True, text=True).stdout
    except FileNotFoundError:
        return None
    net = [l for l in out.splitlines() if "Network controller" in l]
    return any("[8086:" in l for l in net), net


def realtek_wifi():
    """(found, lspci lines) for a Wi-Fi card AirPort_RTW89 drives; None without lspci."""
    try:
        out = subprocess.run(["lspci", "-nn"], capture_output=True, text=True).stdout
    except FileNotFoundError:
        return None
    net = [l for l in out.splitlines() if "Network controller" in l]
    return any(any(f"[10ec:{d}]" in l.lower() for d in RTW89_IDS) for l in net), net


def physical_cores():
    try:
        txt = open("/proc/cpuinfo").read()
        m = re.search(r"^cpu cores\s*:\s*(\d+)", txt, re.M)
        return int(m.group(1)) if m else None
    except OSError:
        return None


PARTMGR = {"Arguments": "", "Auxiliary": False, "Comment": "Partition Manager (github.com/Howarddj/opencore-partmgr)",
           "Enabled": True, "Flavour": "Auto", "FullNvramAccess": False, "Name": "Partition Manager",
           "Path": "PartMgr.efi", "RealPath": True, "TextMode": True}


def partmgr_entry(cfg, oc, log, enable=True):
    """Misc -> Tools entry for PartMgr.efi. RealPath lets it see which partition OpenCore runs from (protected)."""
    tools = cfg.setdefault("Misc", {}).setdefault("Tools", [])
    have = os.path.isfile(os.path.join(oc, "Tools", "PartMgr.efi"))
    mine = [e for e in tools if e.get("Path", "").lower() == "partmgr.efi"]
    if enable and have:
        if not mine:
            tools.append(dict(PARTMGR)); log.append("Misc->Tools: + Partition Manager (PartMgr.efi)")
        for e in mine:
            fix = {k: PARTMGR[k] for k in ("Enabled", "RealPath", "TextMode") if e.get(k) != PARTMGR[k]}
            if fix:
                e.update(fix); log.append("Misc->Tools: Partition Manager: " + ", ".join(f"{k} = {v}" for k, v in fix.items()))
    else:
        for e in mine:
            if e.get("Enabled"):
                e["Enabled"] = False
                log.append("Misc->Tools: switched off Partition Manager" + ("" if have else " (PartMgr.efi not in OC/Tools)"))


def macserial(model):
    """(serial, board serial) for an SMBIOS model, from macserial (fetch-macserial.sh: the matching OpenCore release)."""
    import subprocess, tempfile
    w = tempfile.mkdtemp(prefix="macserial-")
    try:
        exe = subprocess.run(["bash", os.path.join(HERE, "fetch-macserial.sh"), w], capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1]
        out = subprocess.run([exe, "-m", model, "-n", "1"], capture_output=True, text=True, check=True).stdout
    except (subprocess.CalledProcessError, OSError, IndexError) as e:
        sys.exit(f"✗ macserial: {getattr(e, 'stderr', '') or e}")
    finally:
        shutil.rmtree(w, ignore_errors=True)
    m = re.search(r"^\s*(\w{10,14})\s*\|\s*(\w{13,20})\s*$", out, re.M)
    if not m:
        sys.exit(f"✗ macserial gave no serial for {model}: {out.strip()[:200]}")
    return m.group(1), m.group(2)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("efi", help="EFI folder (the one containing OC/)")
    ap.add_argument("--cores", type=int, help="physical CPU cores (default: from /proc/cpuinfo, else 8)")
    ap.add_argument("--intel-wifi", choices=["auto", "yes", "no"], default="auto")
    ap.add_argument("--realtek-wifi", choices=["auto", "yes", "no"], default="auto",
                    help="AirPort_RTW89 for Realtek rtw89 cards such as the RTL8852BE (auto: if lspci shows one)")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-nullarc", action="store_true", help="don't touch boot-args / SIP / SecureBootModel")
    ap.add_argument("--no-partmgr", action="store_true", help="switch off the Partition Manager entry in the picker")
    ap.add_argument("--tahoe-fixes", action="store_true",
                    help="apply what macOS Tahoe needs to boot from this EFI (tahoe_fixes.py: SMBIOS model and serials, "
                         "memory quirks, CPU, HPET, APFS, NVRAM)")
    a = ap.parse_args()

    oc = os.path.join(a.efi, "OC")
    cfgp, kdir, adir = os.path.join(oc, "config.plist"), os.path.join(oc, "Kexts"), os.path.join(oc, "ACPI")
    with open(cfgp, "rb") as f:
        cfg = plistlib.load(f)
    log = []

    # --- Wi-Fi / Bluetooth -------------------------------------------------------------------
    if a.intel_wifi == "auto":
        r = intel_wifi()
        intel = bool(r and r[0])
        if r:
            log.append("Wi-Fi card: " + ("; ".join(x.split(": ", 1)[-1] for x in r[1]) or "none found"))
    else:
        intel = a.intel_wifi == "yes"
    log.append(f"Intel Wi-Fi/Bluetooth kexts: {'enabled' if intel else 'disabled (no Intel card)'}")
    if a.realtek_wifi == "auto":
        r = realtek_wifi()
        realtek = bool(r and r[0])
    else:
        realtek = a.realtek_wifi == "yes"
    if realtek:
        missing = [k for k in RTW89_KEXTS if not os.path.isdir(os.path.join(kdir, k))]
        if not os.path.isdir(os.path.join(kdir, "AMFIPass.kext")):
            missing.append("AMFIPass.kext")
        if missing:
            sys.exit("✗ Realtek Wi-Fi: " + ", ".join(missing) + " not in " + kdir +
                     " (run wifi/fetch-realtek-wifi.sh, then install-into-efi.sh copies them)")

    # --- Kernel -> Add ------------------------------------------------------------------------
    old = cfg.setdefault("Kernel", {}).setdefault("Add", [])
    old_by = {e.get("BundlePath"): e for e in old}
    known = {b for b, *_ in ORDER}
    new = []
    has_map = os.path.isdir(os.path.join(kdir, "UTBMap.kext"))
    for bundle, en, mk, cm in ORDER:
        if not os.path.isdir(os.path.join(kdir, bundle)):
            continue
        en = intel if en is None else en
        if bundle == "UTBDefault.kext" and has_map:
            en = False
        new.append(kext_entry(kdir, bundle, en, mk, cm))
    for e in old:  # keep kexts this kit doesn't know about, in their original order and state
        b = e.get("BundlePath", "")
        if b in known:
            continue
        top = b.split("/")[0]
        if not os.path.isdir(os.path.join(kdir, b)):
            log.append(f"Kernel->Add: dropped {b} (not in Kexts/)"); continue
        if top in DISABLE and e.get("Enabled"):
            e = dict(e, Enabled=False); log.append(f"Kernel->Add: disabled {b} (conflicts with nullarc)")
        new.append(e)
    cfg["Kernel"]["Add"] = new
    log.append(f"Kernel->Add: {len(new)} entries, {sum(e['Enabled'] for e in new)} enabled")
    for e in new:
        if e["BundlePath"] not in old_by:
            log.append(f"  + {e['BundlePath']}{'' if e['Enabled'] else '  (disabled)'}")

    # --- ACPI -> Add --------------------------------------------------------------------------
    aadd = cfg.setdefault("ACPI", {}).setdefault("Add", [])
    have = {e.get("Path") for e in aadd}
    amls = sorted(f for f in os.listdir(adir) if f.lower().endswith(".aml")) if os.path.isdir(adir) else []
    for f in amls:
        if f not in have:
            aadd.append({"Comment": f[:-4], "Enabled": True, "Path": f}); log.append(f"ACPI->Add: + {f}")
    # the SSDTs this kit compiles (acpi/gen_ssdts.py) must load: a config that already lists one switched off
    # (OpenCore's Sample.plist lists SSDT-EC.aml disabled) gets it switched on, now that the file is there
    for e in aadd:
        if e.get("Path") in amls and e.get("Path")[:-4] in KIT_SSDTS and not e.get("Enabled"):
            e["Enabled"] = True; log.append(f"ACPI->Add: switched on {e.get('Path')}")
    for e in aadd:
        if e.get("Path") not in amls and e.get("Enabled"):
            e["Enabled"] = False; log.append(f"ACPI->Add: disabled {e.get('Path')} (file missing)")

    # SSDT-XOSI only works with the _OSI -> XOSI rename. Lenovo firmware (the LOQ's ELAN trackpad TPDB) switches
    # I2C devices on only when _OSI reports Windows 2012+; without the rename macOS answers "Darwin" only and the
    # trackpad stays off. The rename is limited to the DSDT so SSDT-XOSI's own _OSI calls stay _OSI.
    apatch = cfg["ACPI"].setdefault("Patch", [])
    xosi_on = any(e.get("Path") == "SSDT-XOSI.aml" and e.get("Enabled") for e in aadd)
    osi = [p for p in apatch if bytes(p.get("Find", b"")) == b"_OSI" and bytes(p.get("Replace", b"")) == b"XOSI"]
    if xosi_on and not any(p.get("Enabled") for p in osi):
        if osi:
            osi[0]["Enabled"] = True
        else:
            apatch.append({"Base": "", "BaseSkip": 0, "Comment": "_OSI to XOSI (DSDT only, for SSDT-XOSI)", "Count": 0,
                           "Enabled": True, "Find": b"_OSI", "Limit": 0, "Mask": b"", "OemTableId": b"",
                           "Replace": b"XOSI", "ReplaceMask": b"", "Skip": 0, "TableLength": 0, "TableSignature": b"DSDT"})
        log.append("ACPI->Patch: _OSI -> XOSI on (SSDT-XOSI is enabled; without it the I2C trackpad stays off)")
    elif not xosi_on and any(p.get("Enabled") for p in osi):
        for p in osi:
            p["Enabled"] = False
        log.append("ACPI->Patch: _OSI -> XOSI off (no SSDT-XOSI: the firmware's _OSI calls would fail)")

    # --- AMD_Vanilla patches ----------------------------------------------------------------------
    cores = a.cores or physical_cores() or 8
    with open(os.path.join(HERE, "amd", "patches.plist"), "rb") as f:
        amd = plistlib.load(f)["Kernel"]["Patch"]
    managed = {p["Comment"] for p in amd}          # every patch this kit owns, incl. ones it drops
    # Non-monotonic time panic fixes from the tested reference config. AMD_Vanilla's
    # "thread_invoke, thread_dispatch | 12.0+" patch no longer matches from 26.4 (Darwin 25.4), so it is
    # replaced by the reference's split pair (12.0-26.3 + laobamac's 26.4+); exact duplicates are skipped.
    with open(os.path.join(HERE, "amd", "extra-patches.plist"), "rb") as f:
        extra = plistlib.load(f)["Kernel"]["Patch"]
    managed |= {p["Comment"] for p in extra}
    amd = [p for p in amd if not p["Comment"].startswith("Visual | thread_invoke, thread_dispatch | Remove non-monotonic time panic")]
    have_c = {p["Comment"] for p in amd}
    amd += [p for p in extra if p["Comment"] not in have_c]
    for p in amd:
        if CORES_RE in p["Comment"]:
            r = bytearray(p["Replace"]); r[1] = cores; p["Replace"] = bytes(r)
    amd_comments = {p["Comment"] for p in amd}
    kp = cfg["Kernel"].setdefault("Patch", [])
    kept = [p for p in kp if p.get("Comment") not in managed and not p.get("Comment", "").startswith(("algrey |", "Shaneee |", "Goldfish64 |", "CaseySJ |", "XLNC |"))]
    cfg["Kernel"]["Patch"] = kept + amd
    log.append(f"Kernel->Patch: {len(amd)} AMD_Vanilla + time-panic patches (core count {cores}), {len(kept)} other patches kept")

    cfg["Kernel"].setdefault("Emulate", {})["DummyPowerManagement"] = True
    cfg["Kernel"].setdefault("Quirks", {})["ProvideCurrentCpuInfo"] = True

    # --- nullarc NVRAM / security (docs/INSTALL.md section 1) ------------------------------------
    if not a.no_nullarc:
        g = cfg.setdefault("NVRAM", {}).setdefault("Add", {}).setdefault(GUID, {})
        args = g.get("boot-args", "").split()
        add = [x for x in ("keepsyms=1", "revpatch=cpuname,sbvmm", "amfi=0x80", "amfi_get_out_of_my_way=0x1",
                           "-amfipassbeta", "phxdebug=1") if x not in args]
        g["boot-args"] = " ".join(args + add)
        g["csr-active-config"] = bytes.fromhex("7F0A0000")   # 0x0A7F: nullarc + NullMoth (DESIGN.md)
        d = cfg["NVRAM"].setdefault("Delete", {}).setdefault(GUID, [])
        for k in ("boot-args", "csr-active-config"):
            if k not in d:
                d.append(k)
        cfg.setdefault("Misc", {}).setdefault("Security", {})["SecureBootModel"] = "Disabled"
        log.append(f"NVRAM: boot-args = {g['boot-args']}; csr-active-config = 7F0A0000; SecureBootModel = Disabled")

    # --- Realtek Wi-Fi: AirPort_RTW89's own config logic, last, so its Kernel -> Add order wins over the rebuild
    # above and its boot-arg is not pushed around by the nullarc boot-args (a second run then changes nothing)
    cfg["Kernel"].setdefault("Block", [])
    changes = []
    if realtek:
        rtw89_configure.install(cfg, changes)
        # the rebuild above put AMFIPass back in its usual place and install() moved it again: only report the
        # order when it really differs from what the config had
        if [e.get("BundlePath") for e in cfg["Kernel"]["Add"]] == [e.get("BundlePath") for e in old]:
            changes = [c for c in changes if not c.startswith("Kernel -> Add order:")]
        log.append("Realtek Wi-Fi (AirPort_RTW89 0.7.1): " + ("enabled" + "".join("\n  " + c for c in changes)
                                                               if changes else "already set up"))
    else:
        rtw89_configure.uninstall(cfg, changes)
        # upstream's uninstall counts AMFIPass as part of the Wi-Fi stack; nullarc needs it whatever the Wi-Fi
        for e in cfg["Kernel"]["Add"]:
            if e.get("BundlePath") == "AMFIPass.kext" and not e.get("Enabled"):
                e["Enabled"] = True
                changes = [c for c in changes if c != "switched off AMFIPass.kext"]
        log.append("Realtek Wi-Fi (AirPort_RTW89): " + ("switched off" + "".join("\n  " + c for c in changes)
                                                         if changes else "not used (no rtw89 card)"))

    # --- Misc -> Tools: the partition manager -------------------------------------------------------
    partmgr_entry(cfg, oc, log, not a.no_partmgr)

    # --- macOS Tahoe fixes (tahoe_fixes.py) ---------------------------------------------------------
    if a.tahoe_fixes:
        sys.path.insert(0, HERE)
        import tahoe_fixes
        tahoe_fixes.fix(cfg, a.dry_run, log, macserial=macserial, reference=REFERENCE)

    # --- review list -------------------------------------------------------------------------------
    diffs = []
    for path, want in REFERENCE.items():
        cur = cfg
        for k in path:
            cur = cur.get(k, None) if isinstance(cur, dict) else None
        if cur != want:
            diffs.append(f"  {' -> '.join(path)} = {cur!r}  (reference: {want!r})")
    args = cfg.get("NVRAM", {}).get("Add", {}).get("7C436110-AB2A-4BBB-A880-FE41995C9F82", {}).get("boot-args", "")
    for need in ("revpatch=cpuname,sbvmm", "amfi=0x80", "amfi_get_out_of_my_way=0x1", "-amfipassbeta", "phxdebug=1"):
        if need not in args.split():
            diffs.append(f"  boot-args lacks {need}")

    print("\n".join(log))
    if diffs:
        print("\nDiffers from the tested reference config (not changed — review):\n" + "\n".join(diffs))
    if a.dry_run:
        print("\n(dry run: config.plist not written)"); return
    bak = f"{cfgp}.bak-{datetime.datetime.now():%Y%m%d-%H%M%S}"
    shutil.copy2(cfgp, bak)
    with open(cfgp, "wb") as f:
        plistlib.dump(cfg, f)
    print(f"\n✓ wrote {cfgp} (backup: {os.path.basename(bak)})")


if __name__ == "__main__":
    main()
