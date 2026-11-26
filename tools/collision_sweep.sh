#!/bin/bash
# collision_sweep.sh <nullarc source> <nullmoth source> [built PhxAccel binary or object] — kernel names both drivers register.
# Resolves #ifdef NMX_ACCEL the way each build compiles (unifdef), applies nullarc's class-rename header, and compares:
# OSMetaClass names (a duplicate stops the second kext loading), debug.* sysctls including the NVACCEL_CNT counters
# (XNU registers OID_AUTO duplicates silently; lookups by name reach whichever registered first) and boot-args.
# Needs: unifdef, python3. Prints SHARED=0 for every kind when the two can load together.
set -euo pipefail
A=$(cd "$1" && pwd); B=$(cd "$2" && pwd); T=$(mktemp -d)
mkdir -p "$T/a" "$T/b"
(cd "$A/src" && find phxaccel phxbringup phxhda kext amd -type f \( -name '*.cpp' -o -name '*.c' -o -name '*.h' \) 2>/dev/null | while read -r f; do
    mkdir -p "$T/a/$(dirname "$f")"; unifdef -DNMX_ACCEL -DNM_TAHOE -DPHX_FB "$f" > "$T/a/$f" || true; done)
(cd "$B/kexts" && find NVRM NVRMFB NVRMAGDC NVPrimarySelector -type f \( -name '*.cpp' -o -name '*.c' -o -name '*.h' \) 2>/dev/null | while read -r f; do
    mkdir -p "$T/b/$(dirname "$f")"; unifdef -UNMX_ACCEL -DNM_TAHOE "$f" > "$T/b/$f" || true; done)
python3 - "$T" "$A/src/phxaccel/accel/nmx_accel_names.h" <<'PY'
import re, glob, sys
T, hdr = sys.argv[1], sys.argv[2]
ren = dict(re.findall(r"#define\s+(\w+)\s+(\w+)", open(hdr).read()))
def names(side, rename):
    cls, sysc, args = set(), set(), set()
    for p in glob.glob(f"{T}/{side}/**/*.*", recursive=True):
        s = open(p, errors="replace").read()
        # everything under phxaccel/accel is compiled inside nvrm-accel.cpp's translation unit, after nmx_accel_names.h
        inc = rename and ("/phxaccel/accel/" in p or "nmx_accel_names.h" in s)
        for c in re.findall(r"OSDefineMetaClassAnd(?:Abstract)?Structors\(\s*(\w+)", s): cls.add(ren.get(c, c) if inc else c)
        sysc |= set(re.findall(r"SYSCTL_[A-Z0-9_]+\(_debug,\s*OID_AUTO,\s*([a-z_0-9]+)", s))
        sysc |= set(re.findall(r"NVACCEL_CNT\(\s*([a-z_0-9]+)", s))
        args |= set(re.findall(r'PE_parse_boot_argn\("([^"]+)"', s))
    sysc.discard("nm")
    return cls, sysc, args
a, b = names("a", True), names("b", False)
for kind, x, y in zip(("classes", "sysctls", "boot-args"), a, b):
    sh = sorted(x & y)
    print(f"{kind:10} nullarc={len(x):3} nullmoth={len(y):3} SHARED={len(sh)} {' '.join(sh)}")
PY
rm -rf "$T"
# the authoritative check, when a build is at hand: class and sysctl symbols of the compiled PhxAccel
if [ -n "${3:-}" ]; then
    NM=$(command -v llvm-nm || command -v nm)
    printf 'binary     NV-named classes=%s  debug.nvaccel* sysctls=%s  (%s)\n' \
        "$("$NM" "$3" | grep -cE 'ZN[0-9]+NV(Accel|Surface|Resource|SysMemory|VidMemory|Task|MemoryMap|EventMachine|DisplayMachine|DisplayPipe|GLContext|2DContext|CLContext|VideoContext)[0-9A-Z]' || true)" \
        "$("$NM" "$3" | grep -cE '_sysctl__debug_nvaccel' || true)" "$3"
fi
