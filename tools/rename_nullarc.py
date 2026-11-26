#!/usr/bin/env python3
"""Give nullarc's PhxAccel its own sysctl and boot-arg names so it can load next to NullMoth's NVIDIA driver.

  python3 rename_nullarc.py <nullarc source tree> <shared-sysctl-list.txt> [--check]

Why: PhxAccel is NullMoth's accelerator source built with NMX_ACCEL. Its C++ classes are already renamed (NVAccel ->
NMXAccel, src/phxaccel/accel/nmx_accel_names.h), but 57 sysctls under debug. keep NullMoth's names (debug.nvaccelfb,
debug.nvaccel_iop_*, ...). XNU registers an OID_AUTO sysctl without checking its name (bsd/kern/kern_newsysctl.c,
sysctl_register_oid_locked), so with both drivers loaded each name exists twice and a lookup by name -- every
`sysctl -w debug.nvaccelfb=1` that arms a display -- reaches whichever kext registered first. A #define cannot rename them:
SYSCTL_* stringify and token-paste the name, which suppresses macro expansion. So the source is edited.

Renamed: every shared nvaccel_<x> / nvaccelfb -> nmxaccel_<x> / nmxaccelfb, in all three spellings (bare macro argument,
sysctl__debug_<name> symbol, "debug.<name>" string). Boot-args -nvoff -> -phxoff and -nvaccelnoheadless ->
-phxaccelnoheadless (NullMoth's boot guard uses -nvoff to stop the NVIDIA driver; it must not stop the 780M too).
Only nullarc's own kernel and userland trees are touched; docs are left as they are.
"""
import os, re, sys

TREES = ["src/phxaccel", "tools/phxctl", "install"]
EXTS = (".cpp", ".c", ".h", ".sh", ".py", ".plist", ".txt")
BOOTARGS = {'"-nvoff"': '"-phxoff"', '"-nvaccelnoheadless"': '"-phxaccelnoheadless"',
            "(-nvaccelnoheadless)": "(-phxaccelnoheadless)"}


def main():
    root, listfile = sys.argv[1], sys.argv[2]
    check = "--check" in sys.argv
    names = [l.strip() for l in open(listfile) if l.strip()]
    bad = [n for n in names if not re.fullmatch(r"nvaccel(_[a-z0-9_]+|fb)", n)]
    if bad:
        sys.exit(f"unexpected names in the list: {bad}")
    # longest first is not needed (the lookahead forbids partial matches) but keeps the alternation readable
    alt = "|".join(sorted((re.escape(n[len("nvaccel"):]) for n in names), key=len, reverse=True))
    rx = re.compile(r"(?<![A-Za-z0-9])nvaccel(" + alt + r")(?![A-Za-z0-9_])")
    total, files = 0, 0
    for t in TREES:
        base = os.path.join(root, t)
        for dp, _, fs in os.walk(base):
            for f in fs:
                if not f.endswith(EXTS):
                    continue
                p = os.path.join(dp, f)
                s = open(p, encoding="utf-8", errors="surrogateescape").read()
                n2, cnt = rx.subn(lambda m: "nmxaccel" + m.group(1), s)
                if t == "src/phxaccel":
                    for a, b in BOOTARGS.items():
                        cnt += n2.count(a); n2 = n2.replace(a, b)
                if cnt:
                    files += 1; total += cnt
                    print(f"  {cnt:4d}  {os.path.relpath(p, root)}")
                    if not check:
                        open(p, "w", encoding="utf-8", errors="surrogateescape").write(n2)
    print(f"{'would rename' if check else 'renamed'} {total} occurrences in {files} files")


if __name__ == "__main__":
    main()
