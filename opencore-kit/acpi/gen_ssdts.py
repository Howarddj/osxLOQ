#!/usr/bin/env python3
"""Generate the SSDTs an AMD Ryzen laptop needs for macOS from that laptop's own disassembled ACPI.

  python3 gen_ssdts.py <folder with DSDT.dsl, SSDT*.dsl, APIC.dsl> <output folder>

Writes .dsl files (compile them with iasl) and report.txt. Generated:
  SSDT-EC     fake "EC" device under the LPC bridge (macOS USB power needs one named EC;
              the real embedded controller is left alone so battery/ECEnabler keep working)
  SSDT-USBX   USB power properties for AppleBusPowerController
  SSDT-CPUR   legacy Processor objects for macOS, one per enabled MADT Local APIC entry,
              only when the firmware declares CPUs as ACPI0007 Devices (Ryzen 4000+ laptops)
  SSDT-ALS0   fake ambient light sensor, only if the laptop has no ACPI0008 device
Everything added is wrapped in _OSI ("Darwin"), so Linux and Windows see no change.
"""
import os, re, sys, glob

DEV_RE = re.compile(r'^\s*Device\s*\(\s*([\\^A-Z0-9_.]+)\s*\)')
SCOPE_RE = re.compile(r'^\s*Scope\s*\(\s*([\\^A-Z0-9_.]+)\s*\)')
HID_RE = re.compile(r'Name\s*\(\s*_(?:HID|CID)\s*,\s*(?:EisaId\s*\(\s*)?"([A-Z0-9]+)"')
ADR_RE = re.compile(r'Name\s*\(\s*_ADR\s*,\s*(0x[0-9A-Fa-f]+|One|Zero)\s*\)')


def norm(seg):
    return seg.rstrip('_') or seg


def join(base, name):
    """Resolve an ASL name relative to the current scope (a list of segments)."""
    if name.startswith('\\'):
        return [norm(s) for s in name[1:].split('.') if s]
    cur = list(base)
    while name.startswith('^'):
        cur = cur[:-1]; name = name[1:]
    return cur + [norm(s) for s in name.split('.') if s]


def strip_line(l):
    l = re.sub(r'"(?:[^"\\]|\\.)*"', '""', l)
    l = re.sub(r'//.*', '', l)
    return re.sub(r'/\*.*?\*/', '', l)


def parse(path):
    """Return {full_path: {"hids": set, "adr": str|None}} for every Device in a .dsl file."""
    devs, stack, header = {}, [], None
    in_comment = False
    for raw in open(path, errors='replace'):
        line = raw
        if in_comment:
            if '*/' not in line:
                continue
            line = line.split('*/', 1)[1]; in_comment = False
        if '/*' in line and '*/' not in line.split('/*', 1)[1]:
            line = line.split('/*', 1)[0]; in_comment = True
        s = strip_line(line).strip()
        raw_nc = re.sub(r'//.*', '', re.sub(r'/\*.*?\*/', '', line))
        cur = stack[-1][1] if stack and stack[-1][1] is not None else next(
            (p for _, p in reversed(stack) if p is not None), [])
        m = DEV_RE.match(s) or SCOPE_RE.match(s)
        if m:
            p = join(cur, m.group(1))
            header = ('dev' if s.lstrip().startswith('Device') else 'scope', p)
            if header[0] == 'dev':
                devs.setdefault('.'.join(p), {'hids': set(), 'adr': None})
        else:
            dpath = next((p for k, p in reversed(stack) if k == 'dev'), None)
            if dpath is not None:
                key = '.'.join(dpath)
                for h in HID_RE.findall(raw_nc):
                    devs[key]['hids'].add(h)
                a = ADR_RE.search(s)
                if a and len(stack) and stack[-1][0] == 'dev':
                    devs[key]['adr'] = a.group(1)
        for ch in s:
            if ch == '{':
                if header and s.startswith('{'):
                    stack.append(header)
                elif header and (DEV_RE.match(s) or SCOPE_RE.match(s)):
                    stack.append(header)
                else:
                    stack.append(('blk', None))
                header = None
            elif ch == '}':
                if stack:
                    stack.pop()
        if s and not s.startswith('{') and not (DEV_RE.match(s) or SCOPE_RE.match(s)):
            header = None
    return devs


def madt_cpus(apic):
    """Enabled Local APIC / x2APIC entries -> list of processor UIDs (in MADT order)."""
    ids, cur, kind = [], None, None
    for l in open(apic, errors='replace'):
        if 'Subtable Type' in l:
            if cur is not None:
                ids.append(cur)
            cur = None
            kind = 'x2' if 'x2APIC' in l else ('l' if 'Processor Local APIC' in l else None)
        elif kind == 'l' and 'Processor ID' in l:
            cur = int(l.rsplit(':', 1)[1].strip(), 16)
        elif kind == 'x2' and 'Processor UID' in l:
            cur = int(l.rsplit(':', 1)[1].strip(), 16)
        elif kind and 'Processor Enabled' in l and cur is not None:
            if l.rsplit(':', 1)[1].strip() != '1':
                cur = None
    if cur is not None:
        ids.append(cur)
    return ids


def asl_path(p):
    return '\\' + '.'.join(s.ljust(4, '_') for s in p)


DARWIN_STA = '''            Method (_STA, 0, NotSerialized)
            {
                If (_OSI ("Darwin"))
                {
                    Return (0x0F)
                }
                Else
                {
                    Return (Zero)
                }
            }'''


def main():
    src, out = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    devs = {}
    files = [f for f in sorted(glob.glob(os.path.join(src, '*.dsl'))) if not os.path.basename(f).upper().startswith(('APIC', 'FACP', 'SSDT-'))]
    for f in files:
        for k, v in parse(f).items():
            d = devs.setdefault(k, {'hids': set(), 'adr': None})
            d['hids'] |= v['hids']; d['adr'] = d['adr'] or v['adr']
    rep = [f'Parsed {len(files)} tables, {len(devs)} devices.']
    made = []

    # --- LPC bridge and EC ---------------------------------------------------------
    def adr(v):
        a = v['adr']
        if not a:
            return None
        return {'Zero': 0, 'One': 1}[a] if a in ('Zero', 'One') else int(a, 16)
    lpc = [k for k, v in devs.items() if adr(v) == 0x00140003]
    lpc = sorted(lpc, key=len)
    ecs = [k for k, v in devs.items() if 'PNP0C09' in v['hids']]
    rep.append(f'LPC bridge (_ADR 0x00140003): {lpc or "NOT FOUND"}')
    rep.append(f'Embedded controller(s) PNP0C09: {ecs or "none"}')
    if any(k.split('.')[-1] == 'EC' for k in ecs):
        rep.append('SSDT-EC: skipped, an EC device named "EC" already exists.')
    elif lpc:
        lp = lpc[0].split('.')
        open(os.path.join(out, 'SSDT-EC.dsl'), 'w').write(f'''/*
 * Fake EC device for macOS (laptop variant). Generated by gen_ssdts.py.
 * LPC bridge: {asl_path(lp)}; real EC: {", ".join(asl_path(e.split(".")) for e in ecs) or "none"} (left untouched)
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "SsdtEC", 0x00001000)
{{
    External ({asl_path(lp)}, DeviceObj)

    Scope ({asl_path(lp)})
    {{
        Device (EC)
        {{
            Name (_HID, "ACID0001")  // _HID: Hardware ID
{DARWIN_STA}
        }}
    }}
}}
''')
        made.append('SSDT-EC')
    else:
        rep.append('SSDT-EC: NOT generated — no LPC bridge found. Check the report and create it by hand.')

    # --- USBX (generic) ---------------------------------------------------------------
    open(os.path.join(out, 'SSDT-USBX.dsl'), 'w').write(f'''/*
 * USB power properties for macOS. Generated by gen_ssdts.py.
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "SsdtUsbx", 0x00001000)
{{
    Scope (\\_SB)
    {{
        Device (USBX)
        {{
            Name (_ADR, Zero)  // _ADR: Address
            Method (_DSM, 4, NotSerialized)  // _DSM: Device-Specific Method
            {{
                If ((Arg2 == Zero))
                {{
                    Return (Buffer (One)
                    {{
                         0x03
                    }})
                }}

                Return (Package (0x08)
                {{
                    "kUSBSleepPowerSupply",
                    0x13EC,
                    "kUSBSleepPortCurrentLimit",
                    0x0834,
                    "kUSBWakePowerSupply",
                    0x13EC,
                    "kUSBWakePortCurrentLimit",
                    0x0834
                }})
            }}

{DARWIN_STA}
        }}
    }}
}}
''')
    made.append('SSDT-USBX')

    # --- CPUR ---------------------------------------------------------------------------
    cpudevs = sorted(k for k, v in devs.items() if 'ACPI0007' in v['hids'])
    apic = next(iter(glob.glob(os.path.join(src, 'APIC.dsl'))), None)
    uids = madt_cpus(apic) if apic else []
    rep.append(f'ACPI0007 CPU devices: {len(cpudevs)} {cpudevs[:3]}{"..." if len(cpudevs) > 3 else ""}')
    rep.append(f'MADT enabled processors: {len(uids)} (UIDs {", ".join(hex(u) for u in uids)})')
    # Externals referenced in DSDT also reveal Device-style CPUs when the defining SSDT wasn't dumped
    ext = set()
    for f in files:
        for l in open(f, errors='replace'):
            m = re.search(r'External \(([\\A-Z0-9_.]+), DeviceObj\)', l)
            if m and re.fullmatch(r'C[0-9A-F]{3}', norm(m.group(1).split('.')[-1])) and 'PLTF' in m.group(1):
                ext.add(m.group(1))
    if ext and not cpudevs:
        rep.append(f'CPU devices referenced as External (defined in an SSDT): {len(ext)}')
    legacy = []
    for f in files:
        legacy += re.findall(r'^\s*Processor \((\w+)', open(f, errors='replace').read(), re.M)
    if legacy:
        rep.append(f'SSDT-CPUR: skipped, firmware already has legacy Processor objects ({len(legacy)}).')
    elif not uids:
        rep.append('SSDT-CPUR: NOT generated — APIC.dsl (MADT) missing or has no enabled processors.')
    elif not (cpudevs or ext):
        rep.append('SSDT-CPUR: skipped, no ACPI0007 CPU devices found.')
    else:
        sta = DARWIN_STA
        body = '\n\n'.join(f'        Processor (PR{i:02X}, 0x{u:02X}, 0x00000000, 0x00)\n        {{\n{sta}\n        }}'
                            for i, u in enumerate(uids))
        open(os.path.join(out, 'SSDT-CPUR.dsl'), 'w').write(f'''/*
 * Legacy Processor objects for macOS. Generated by gen_ssdts.py.
 * Firmware declares {len(cpudevs) or len(ext)} CPUs as ACPI0007 Devices; macOS needs Processor objects.
 * Processor IDs are the {len(uids)} enabled Local APIC UIDs from this machine's MADT.
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "CPUR", 0x00001000)
{{
    Scope (\\_SB)
    {{
{body}
    }}
}}
''')
        made.append('SSDT-CPUR')

    # --- ALS0 -----------------------------------------------------------------------------
    als = [k for k, v in devs.items() if 'ACPI0008' in v['hids']]
    if als:
        rep.append(f'SSDT-ALS0: skipped, ambient light sensor exists: {als}')
    else:
        open(os.path.join(out, 'SSDT-ALS0.dsl'), 'w').write(f'''/*
 * Fake ambient light sensor so macOS keeps display brightness settings. Generated by gen_ssdts.py.
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "ALS0", 0x00001000)
{{
    Scope (\\_SB)
    {{
        Device (ALS0)
        {{
            Name (_HID, "ACPI0008" /* Ambient Light Sensor Device */)  // _HID: Hardware ID
            Name (_CID, "smc-als")  // _CID: Compatible ID
            Name (_ALI, 0x012C)  // _ALI: Ambient Light Illuminance
            Name (_ALR, Package (0x01)  // _ALR: Ambient Light Response
            {{
                Package (0x02)
                {{
                    0x64,
                    0x012C
                }}
            }})
{DARWIN_STA}
        }}
    }}
}}
''')
        made.append('SSDT-ALS0')

    # --- extra facts worth knowing ----------------------------------------------------------
    i2c = sorted(k for k, v in devs.items() if 'AMDI0010' in v['hids'])
    hid = sorted(k for k, v in devs.items() if 'PNP0C50' in v['hids'])
    rep.append(f'I2C controllers (AMDI0010): {len(i2c)}; I2C HID devices (trackpad/touchscreen): {hid or "none"}')
    rep.append('Generated: ' + ', '.join(made))
    open(os.path.join(out, 'report.txt'), 'w').write('\n'.join(rep) + '\n')
    print('\n'.join(rep))


if __name__ == '__main__':
    main()
