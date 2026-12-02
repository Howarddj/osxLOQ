"""What macOS Tahoe needs from this laptop's OpenCore config to boot after installation (update_config.py --tahoe-fixes,
osxLOQ Setup's OpenCore step). Each fix is one that this laptop needed in practice:

  SMBIOS     a model macOS 26 boots on: other models get the prohibited sign from boot.efi before any verbose text.
             An unsupported model becomes MacBookPro16,1 with a new serial number and board serial (macserial, from
             the matching OpenCore release); a placeholder board serial (M0000000000000001 and the like) or a missing
             serial gets new ones too. A supported model with real serials is left alone (iCloud and iMessage use them).
             SystemUUID and ROM are filled in only when empty or all zeros (ROM: this machine's network address).
  memory     the quirks that work on the LOQ: DevirtualiseMmio and SetupVirtualMap off (DevirtualiseMmio unmaps the
             firmware flash its NVRAM code uses: a page fault 0.37 s into boot), EnableWriteUnprotector off with
             RebuildAppleMemoryMap and SyncRuntimePermissions on, and the rest of the tested reference (update_config.py
             REFERENCE)
  CPU        ProvideCurrentCpuInfo on (AMD on macOS 26)
  ACPI       an SSDT-HPET without its _CRS -> XCRS rename does nothing but can collide: switched off
  APFS       OpenCore's APFS driver loading on (UEFI -> APFS -> EnableJumpstart), so the installed system is listed
  NVRAM      boot-args and csr-active-config in NVRAM -> Delete, so values stored in NVRAM can't override the config

fix(cfg, dry, log, macserial=None) changes cfg in place and returns the list of changes. With dry=True new serials are
announced, not generated (no download). macserial: a function returning (serial, mlb) for a model.
"""
import os, re, uuid

TAHOE_MODELS = {"iMac20,1", "iMac20,2", "MacPro7,1", "MacBookPro16,1", "MacBookPro16,2", "MacBookPro16,4"}
TARGET = "MacBookPro16,1"
GUID = "7C436110-AB2A-4BBB-A880-FE41995C9F82"
QUIRKS = {   # beyond update_config.py's REFERENCE
    ("Kernel", "Quirks", "ProvideCurrentCpuInfo"): True,
    ("UEFI", "APFS", "EnableJumpstart"): True,
}


def placeholder(s):
    """Empty, or a made-up serial: M0000000000000001, W00000000001, 000000000000 and the like."""
    s = (s or "").strip().upper()
    return not s or bool(re.fullmatch(r"[A-Z]{0,3}0{6,}[0-9]?", s))


def mac_address():
    """This machine's first physical network address (for ROM), else None."""
    base = os.environ.get("TAHOE_FIXES_NET", "/sys/class/net")
    try:
        ifs = sorted(os.listdir(base))
    except OSError:
        return None
    for i in sorted(ifs, key=lambda n: (not n.startswith(("en", "eth")), n)):
        if not os.path.exists(os.path.join(base, i, "device")):
            continue
        try:
            a = open(os.path.join(base, i, "address")).read().strip()
        except OSError:
            continue
        if re.fullmatch(r"([0-9a-f]{2}:){5}[0-9a-f]{2}", a) and a != "00:00:00:00:00:00":
            return bytes.fromhex(a.replace(":", ""))
    return None


def _set(cfg, path, want, changes, why=""):
    cur = cfg
    for k in path[:-1]:
        cur = cur.setdefault(k, {})
    if cur.get(path[-1]) != want:
        changes.append(f"{' -> '.join(path)}: {cur.get(path[-1])!r} -> {want!r}" + (f"  ({why})" if why else ""))
        cur[path[-1]] = want


def fix(cfg, dry, log, macserial=None, reference=None):
    changes = []
    g = cfg.setdefault("PlatformInfo", {}).setdefault("Generic", {})
    model, serial, mlb = g.get("SystemProductName", ""), g.get("SystemSerialNumber", ""), g.get("MLB", "")
    why = (f"{model or 'no model'} does not boot macOS 26" if model not in TAHOE_MODELS
           else "the serial number is missing" if placeholder(serial)
           else "the board serial is a placeholder" if placeholder(mlb) else None)
    if why:
        new_model = model if model in TAHOE_MODELS else TARGET
        if dry or not macserial:
            changes.append(f"SMBIOS: {model} -> {new_model}, new serial number and board serial ({why})")
            g["SystemProductName"] = new_model
        else:
            s, m = macserial(new_model)
            changes.append(f"SMBIOS: {model} -> {new_model}, serial {serial or '-'} -> {s}, board serial {mlb or '-'} -> {m} ({why})")
            g.update(SystemProductName=new_model, SystemSerialNumber=s, MLB=m)
    su = str(g.get("SystemUUID", ""))
    try:
        bad_uuid = uuid.UUID(su).int == 0
    except ValueError:
        bad_uuid = True
    if bad_uuid:
        new = str(uuid.uuid4()).upper()
        changes.append(f"SMBIOS: SystemUUID {su or '-'} -> {new}"); g["SystemUUID"] = new
    rom = bytes(g.get("ROM", b"") or b"")
    if len(rom) != 6 or not any(rom):
        mac = mac_address() or uuid.uuid4().bytes[:6]
        changes.append(f"SMBIOS: ROM {rom.hex() or '-'} -> {mac.hex()} (this machine's network address)"); g["ROM"] = mac

    for path, want in list((reference or {}).items()) + list(QUIRKS.items()):
        if path == ("PlatformInfo", "Generic", "SystemProductName"):
            continue
        _set(cfg, path, want, changes)

    acpi = cfg.setdefault("ACPI", {})
    hpet_rename = any(p.get("Enabled") and "HPET" in (p.get("Comment") or "").upper() for p in acpi.get("Patch", []))
    for a in acpi.get("Add", []):
        if a.get("Enabled") and (a.get("Path") or "").upper().startswith("SSDT-HPET") and not hpet_rename:
            a["Enabled"] = False
            changes.append(f"ACPI -> Add: {a['Path']} off (its HPET _CRS -> XCRS rename is not enabled: it does nothing "
                           "here but can collide)")

    d = cfg.setdefault("NVRAM", {}).setdefault("Delete", {}).setdefault(GUID, [])
    for k in ("boot-args", "csr-active-config"):
        if k not in d:
            d.append(k); changes.append(f"NVRAM -> Delete: + {k} (the config's value is used, not one stored in NVRAM)")

    log.append("macOS Tahoe fixes: " + (f"{len(changes)} change(s)" + "".join("\n  " + c for c in changes)
                                         if changes else "nothing needed"))
    return changes
