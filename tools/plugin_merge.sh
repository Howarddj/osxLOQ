#!/bin/bash
# plugin_merge.sh <nullarc source> <nullmoth source at v3.1, patched> <out dir>
# Three-way merge of nullarc's plugin changes (base: NullMoth v2.4.1, which nullarc's src/nmplugin started from) onto
# NullMoth v3.1. The combined package ships v3.1's plugin; this regenerates the merge for porting the nullarc-only
# features listed in PORTING.md. Conflicts are written in diff3 style.
set -euo pipefail
A=$(cd "$1" && pwd)/src/nmplugin; C=$(cd "$2" && pwd); OUT=$3; mkdir -p "$OUT"
BASE=$(mktemp -d); git -C "$C" fetch -q --depth 1 origin tag v2.4.1; git -C "$C" archive v2.4.1 plugin | tar -x -C "$BASE"
n=0
for f in NVMTLDevice.m NVMTLEmbedded.m NVMTLEventSync.m NVMTLLibraryLoad.m NVMTLObjects.h NVMTLObjects.m nvmtl_vk.c nvmtl_vk.h; do
    cp "$C/plugin/$f" "$OUT/$f"
    git merge-file --diff3 -L v3.1 -L v2.4.1 -L nullarc "$OUT/$f" "$BASE/plugin/$f" "$A/$f" >/dev/null 2>&1 || true
    c=$(grep -c '^<<<<<<<' "$OUT/$f" || true); n=$((n+c)); printf '  %-20s %s conflicts\n' "$f" "$c"
done
echo "$n conflict regions in $OUT"; rm -rf "$BASE"
