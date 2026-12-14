#!/bin/bash
# build-combined.sh — build the combined nullarc (Radeon 780M) + NullMoth (NVIDIA RTX) package. Run on a Mac (Tahoe 26.x)
# with the Xcode Command Line Tools (xcode-select --install). Needs network for the pinned sources and release assets.
#
#   ./build-combined.sh                 everything below, into ./payload
#   ./build-combined.sh --stage-only <PhxAccel.kext> <NVMTLDriver binary>
#                                       skip the compiles and assemble the payload from prebuilt parts (used by the tests)
#
# What it does
#   1. fetch, by commit and SHA-256: NullMoth v3.1 source + nullmoth-nvidia-3.4.1.tar.gz, nullarc v0.4.0-alpha source +
#      nullarc-0.4.0-alpha.zip, acidanthera/MacKernelSDK, KhronosGroup/Vulkan-Headers
#   2. apply patches/ (git apply --check first) and run NullMoth's host tests with the new rules
#   3. build PhxAccel.kext from the patched nullarc source (its own src/phxaccel/build.sh)
#   4. build the patched NVMTLDriver plugin from NullMoth's source (the compile line of its build/build_plugin.sh)
#   5. assemble ./payload for install-combined.sh: NullMoth's official package untouched, nullarc's parts, the plugin,
#      the merged allow list, prime-select, and a SHA-256 manifest
# Licence: both projects' plugin and accelerator code is PolyForm Noncommercial 1.0.0 — build and use this for
# noncommercial purposes only, and keep their LICENSE files with it (the payload does).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$HERE/work}
PAY=${PAY:-$HERE/payload}

NM_REPO=https://github.com/nullmoth/nvidia-macos-driver.git
NM_TAG=v3.4.1;          NM_COMMIT=f2ca179bedcfb96eeff35aec2947648a434850c2
NM_PKG=nullmoth-nvidia-3.4.1.tar.gz
NM_PKG_SHA=10919508bb2e3927e638f90b7b9e95af4aff96107fbd0821dea4c68866d55e2e
NA_REPO=https://github.com/luuumi-dev/nullarc.git
NA_TAG=v0.4.0-alpha;  NA_COMMIT=9dd76b604fca5e0125bd3caa5723df0f611ff27f
NA_ZIP=nullarc-0.4.0-alpha.zip
NA_ZIP_SHA=dcfeaa04917719683487b24259933b6ea84513a840cc862a68cd91205af47bbb   # no SHA256SUMS is published for 0.4.0; measured 2026-11-26
VK_TAG=v1.4.362;      VK_COMMIT=ee2ec5fd83dafce291024683b50dc89219333076
PHX_IDS="0x19001002 0x15bf1002 0x15c81002 0x164e1002"   # 0.4.0's PhxBringup still matches only 0x1900 (Hawk Point)

say() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "$*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

STAGE_ONLY=0
if [ "${1:-}" = --stage-only ]; then
    STAGE_ONLY=1; PREBUILT_ACCEL=${2:?--stage-only <PhxAccel.kext> <NVMTLDriver>}; PREBUILT_PLUGIN=${3:?--stage-only <PhxAccel.kext> <NVMTLDriver>}
fi
if [ $STAGE_ONLY = 0 ]; then
    [ "$(uname)" = Darwin ] || die "run this on the Mac (it compiles a kext and a Metal plugin)"
    xcrun --find clang >/dev/null 2>&1 || die "Xcode Command Line Tools are missing: xcode-select --install"
    # NullMoth 3.1's plugin implements macOS 26 Metal API (MTL4*, sparse tiers): it compiles only against the 26 SDK
    # (it still runs on 15: minos 15.0). An older SDK fails with ~100 "expected a type" errors.
    sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || echo 0); say "macOS SDK $sdk ($(xcode-select -p))"
    [ "${sdk%%.*}" -ge 26 ] 2>/dev/null || die "macOS SDK $sdk: the plugin needs the macOS 26 SDK (Xcode 26 or its Command Line Tools; xcode-select -s)"
fi
mkdir -p "$WORK"

# ------------------------------------------------------------------------------ 1. fetch
fetch_repo() {   # dir repo tag commit
    if [ ! -d "$WORK/$1/.git" ]; then git clone -q --depth 1 --branch "$3" "$2" "$WORK/$1"; fi
    [ "$(git -C "$WORK/$1" rev-parse HEAD)" = "$4" ] || die "$1 is not at $3 ($4)"
}
fetch_asset() {  # file url sha
    [ -f "$WORK/$1" ] || curl -fL --retry 3 -o "$WORK/$1" "$2"
    [ "$(sha "$WORK/$1")" = "$3" ] || die "$1: SHA-256 mismatch (expected $3)"
}
say "== 1. sources and release assets"
fetch_repo nullmoth "$NM_REPO" "$NM_TAG" "$NM_COMMIT"
fetch_repo nullarc  "$NA_REPO" "$NA_TAG" "$NA_COMMIT"
fetch_asset "$NM_PKG" "https://github.com/nullmoth/nvidia-macos-driver/releases/download/$NM_TAG/$NM_PKG" "$NM_PKG_SHA"
fetch_asset "$NA_ZIP" "https://github.com/luuumi-dev/nullarc/releases/download/$NA_TAG/$NA_ZIP" "$NA_ZIP_SHA"
if [ $STAGE_ONLY = 0 ]; then
    [ -d "$WORK/MacKernelSDK" ] || git clone -q --depth 1 https://github.com/acidanthera/MacKernelSDK.git "$WORK/MacKernelSDK"
    # headers at the version of the Vulkan loader both packages ship (libvulkan.1.4.362)
    fetch_repo Vulkan-Headers https://github.com/KhronosGroup/Vulkan-Headers.git "$VK_TAG" "$VK_COMMIT"
fi
say "  ✓ NullMoth $NM_TAG, nullarc $NA_TAG (commits and SHA-256 checked)"

# ------------------------------------------------------------------------------ 2. patches + tests
say "== 2. patches"
apply() {   # repo patch
    if git -C "$WORK/$1" apply --check "$2" 2>/dev/null; then git -C "$WORK/$1" apply "$2"; say "  ✓ applied $(basename "$2")"
    elif git -C "$WORK/$1" apply --check -R "$2" 2>/dev/null; then say "  ✓ $(basename "$2") already applied"
    else die "$(basename "$2") does not apply to $1"; fi
}
apply nullmoth "$HERE/patches/nullmoth-45040e9-combined.patch"
apply nullarc  "$HERE/patches/nullarc-v0.4.0-alpha-combined.patch"
cc -I "$WORK/nullmoth/plugin" "$WORK/nullmoth/tools/test_card_select.c" -o "$WORK/test_card_select"
cc -I "$WORK/nullmoth/plugin" "$WORK/nullmoth/tools/test_gpu_policy.c" -o "$WORK/test_gpu_policy"
"$WORK/test_card_select" | tail -1 | grep -q "PASS all arms" || { "$WORK/test_card_select" | grep FAIL; die "card-select tests failed"; }
"$WORK/test_gpu_policy" | tail -1 | grep -q "^0 failed" || die "gpu-policy tests failed"
say "  ✓ NullMoth's card-select and GPU-policy tests pass with the combined rules"

# ------------------------------------------------------------------------------ 3./4. build
if [ $STAGE_ONLY = 0 ]; then
    say "== 3. PhxAccel.kext (patched nullarc source)"
    (cd "$WORK/nullarc/src/phxaccel" && ./build.sh "$WORK/MacKernelSDK" >/dev/null)
    ACCEL="$WORK/nullarc/src/phxaccel/build/PhxAccel.kext"
    # dumped to files, not piped into grep -q: grep stops reading early and under pipefail the writer's SIGPIPE fails the check
    strings -a "$ACCEL/Contents/MacOS/PhxAccel" > "$WORK/accel.strings"; nm "$ACCEL/Contents/MacOS/PhxAccel" > "$WORK/accel.nm"
    grep -qx -- -phxoff "$WORK/accel.strings" || die "built PhxAccel lacks -phxoff"
    grep -qx -- -nvoff "$WORK/accel.strings" && die "built PhxAccel still answers -nvoff"
    grep -q '_sysctl__debug_nmxaccelfb$' "$WORK/accel.nm" || die "built PhxAccel has no debug.nmxaccelfb"
    # the binary, not the source: the source keeps NullMoth's NVIDIA-only #else branches, which this build never compiles
    grep -qE '_sysctl__debug_nvaccel' "$WORK/accel.nm" && die "built PhxAccel still registers debug.nvaccel* sysctls"
    say "  ✓ built; every sysctl is debug.nmxaccel*, -phxoff present, -nvoff absent"

    say "== 4. NVMTLDriver (NullMoth $NM_TAG plugin + combined rules)"
    P="$WORK/nullmoth/plugin"; PLUG="$WORK/NVMTLDriver"
    # NullMoth's release compile line (build/build_plugin_release.sh), with Vulkan-Headers in place of its Mesa include dir
    (cd "$P" && xcrun clang -arch x86_64 -mmacosx-version-min=15.0 -bundle -fobjc-arc -O1 -DNVMTL_RELEASE=1 \
        -Wno-protocol -Wno-incomplete-implementation -Werror=unguarded-availability-new \
        -I"$WORK/Vulkan-Headers/include" -o "$PLUG" \
        NVMTLDevice.m nvmtl_dlss.c dlss/elfhost.c dlss/lnxlibc.c \
        -framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework CoreFoundation \
        -framework MetalFX -liconv) 2> "$WORK/plugin.err" \
        || { grep -A2 ': error:' "$WORK/plugin.err" | head -12
             say "  error kinds:"; grep -o 'error: .*' "$WORK/plugin.err" | sed -E "s/'[^']*'/'…'/g" | sort | uniq -c | sort -rn | head -15
             if grep -q "expected a type\|must have its declaration in interface" "$WORK/plugin.err"; then
                 say "  The macOS $sdk SDK lacks Metal API that NullMoth's plugin implements. CI: the 26.2 SDK (Xcode 26.3) fails,"
                 say "  the 26.5 SDK (Xcode 26.6) builds it. Install the newest Xcode 26 and select it: sudo xcode-select -s /Applications/Xcode.app"
             fi
             die "plugin compile failed (full log: $WORK/plugin.err)"; }
    # the same gates as NullMoth's release: no more warnings than its ceiling (0), and loadable on macOS 15 as well as 26
    bash "$WORK/nullmoth/build/warn_ceiling.sh" plugin "$(grep -c ': warning:' "$WORK/plugin.err" || true)" "$WORK/plugin.err" \
        || die "plugin compile warnings above NullMoth's ceiling"
    minos=$(vtool -show-build "$PLUG" 2>/dev/null | awk '/minos/{print $2; exit}')
    [ "$minos" = 15.0 ] || die "plugin minos is ${minos:-unknown}, not 15.0"
    codesign -f -s - "$PLUG" 2>/dev/null || true
    strings -a "$PLUG" > "$WORK/plugin.strings"
    grep -q "panel on the AMD/Intel GPU, NVIDIA headless" "$WORK/plugin.strings" || die "plugin lacks the combined primary rule"
    grep -q "debug.nmxaccelfb" "$WORK/plugin.strings" || die "plugin lacks the per-GPU arm switch"
    say "  ✓ built"
else
    ACCEL=$PREBUILT_ACCEL; PLUG=$PREBUILT_PLUGIN; say "== 3./4. skipped (--stage-only)"
fi

# ------------------------------------------------------------------------------ 5. payload
say "== 5. payload -> $PAY"
rm -rf "$PAY"; mkdir -p "$PAY"/{nullmoth,nullarc/gpu/phxctl,nullarc/gpu/fw,nullarc/nvmtl,nullarc/EFI/OC/Kexts,nullarc/Library/Extensions,combined,prime-select,licenses}
tar -xzf "$WORK/$NM_PKG" -C "$PAY/nullmoth"                    # the official package, untouched (its installer checks it)
[ -f "$PAY/nullmoth/pkgroot/install.sh" ] || die "unexpected NullMoth package layout"
NA="$WORK/na-release"; rm -rf "$NA"; mkdir -p "$NA"; ditto -x -k "$WORK/$NA_ZIP" "$NA" 2>/dev/null || unzip -q "$WORK/$NA_ZIP" -d "$NA"
R="$NA/nullarc-0.4.0-alpha"; [ -d "$R/gpu" ] || die "unexpected nullarc package layout"
# PhxBringup from the release, with the Phoenix IDs and an ad-hoc signature
cp -R "$R/EFI/OC/Kexts/PhxBringup.kext" "$PAY/nullarc/EFI/OC/Kexts/"
/usr/libexec/PlistBuddy -c "Set :IOKitPersonalities:PhxBringup:IOPCIMatch $PHX_IDS" \
    "$PAY/nullarc/EFI/OC/Kexts/PhxBringup.kext/Contents/Info.plist" 2>/dev/null \
  || python3 - "$PAY/nullarc/EFI/OC/Kexts/PhxBringup.kext/Contents/Info.plist" "$PHX_IDS" <<'EOF'
import plistlib, sys
f, ids = sys.argv[1], sys.argv[2]; p = plistlib.load(open(f, "rb")); p["IOKitPersonalities"]["PhxBringup"]["IOPCIMatch"] = ids
plistlib.dump(p, open(f, "wb"))
EOF
codesign --force --sign - "$PAY/nullarc/EFI/OC/Kexts/PhxBringup.kext" >/dev/null 2>&1 || true
cp -R "$ACCEL" "$PAY/nullarc/Library/Extensions/PhxAccel.kext"
# boot-time bring-up: patched scripts from source (identical to the release apart from the patch), binaries + firmware from the release
for f in phxboot.sh full.sh bringup5.sh kinst.sh local.phxboot.plist; do cp "$WORK/nullarc/tools/phxctl/$f" "$PAY/nullarc/gpu/"; done
cp "$R"/gpu/phxctl/* "$PAY/nullarc/gpu/phxctl/"; cp "$R"/gpu/fw/*.bin "$PAY/nullarc/gpu/fw/"
cp "$R/PhxGPU/nvmtl/libvulkan_radeon.dylib" "$R/PhxGPU/nvmtl/radeon_icd.json" "$PAY/nullarc/nvmtl/"
# the loader both ship is the same file; check it so a future release that changes it is noticed
cmp -s "$R/PhxGPU/nvmtl/libvulkan.1.4.362.dylib" "$PAY/nullmoth/pkgroot/Library/GPUBundles/nvmtl/libvulkan.1.4.362.dylib" \
    || die "the two packages ship different Vulkan loaders; check before combining"
cp "$PLUG" "$PAY/combined/NVMTLDriver"
cat > "$PAY/combined/nvmtl-allow.txt" <<'EOF'
# combined nullarc + NullMoth: every process gets a Metal device; WindowServer only on an armed GPU (each GPU's own switch).
# Which GPU a process gets is decided by the plugin (nvmultigpu=1, NVMTL_CARD, prime-select).
# Denied: background neural-network users that hung the 780M (nullarc phxboot.sh, 2026-10-21).
-mediaanalysisd
-photoanalysisd
-Spotlight
*
!WindowServer
EOF
cp "$HERE"/prime-select/* "$PAY/prime-select/"
cp "$HERE/install-combined.sh" "$HERE/uninstall-combined.sh" "$PAY/"
cp "$WORK/nullmoth/LICENSE" "$PAY/licenses/NullMoth-LICENSE.txt"; cp "$WORK/nullarc/LICENSE" "$PAY/licenses/nullarc-LICENSE.txt"
cp -R "$WORK/nullarc/LICENSES" "$PAY/licenses/nullarc-LICENSES"
chmod 755 "$PAY"/*.sh "$PAY"/nullarc/gpu/*.sh "$PAY"/nullarc/gpu/phxctl/* "$PAY"/prime-select/prime-select "$PAY"/prime-select/prime-run
(cd "$PAY" && find . -type f ! -name MANIFEST.sha256 ! -path './nullmoth/*' -print0 | sort -z | xargs -0 shasum -a 256 > MANIFEST.sha256)
say "  ✓ payload ready ($(du -sh "$PAY" | cut -f1)). Next, on this Mac:  cd payload && sudo ./install-combined.sh --check"
