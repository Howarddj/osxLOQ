#!/bin/bash
# install-combined.sh — install the combined nullarc (Radeon 780M) + NullMoth (NVIDIA) driver from ./payload (made by
# build-combined.sh). Run with sudo, on the laptop, booted through OpenCore with PhxBringup.kext in Kernel -> Add.
#
#   sudo ./install-combined.sh --check     checks only, nothing changed
#   sudo ./install-combined.sh             install, then set prime-select on-demand; restart afterwards
#   sudo ./install-combined.sh --overlay   only re-apply the combined plugin, Radeon Vulkan driver and allow list
#                                          (after NullMoth's 1401 app updated its driver over them)
# Order (each step stops the install if it fails):
#   1. checks (macOS 26, SIP relaxed, AMFI boot-args, PhxBringup running, both GPUs present, payload intact)
#   2. a standalone nullarc's links in /Library/GPUBundles are removed (its plugin would shadow the combined one)
#   3. PhxAccel.kext into /Library/Extensions, then NullMoth's official install.sh (it verifies its own package and
#      builds the Auxiliary kernel collection from /Library/Extensions, so PhxAccel goes in with the NVIDIA kexts)
#   4. the collection is checked for all of: com.luuumi.PhxAccel com.nullmoth.NVRM .NVAccel .NVRMFB .NVRMAGDC
#   5. overlay: combined NVMTLDriver binary, Radeon Vulkan driver + ICD in /Library/GPUBundles/nvmtl, merged allow list
#   6. nullarc bring-up (/Users/Shared/gpu, LaunchDaemon local.phxboot) in combined mode, WindowServer on the 780M
#   7. prime-select + prime-run in /usr/local/bin, its login agent, mode on-demand (edits OpenCore's config.plist)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
G=/Users/Shared/gpu; GB=/Library/GPUBundles; EXT=/Library/Extensions
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
WANT="com.luuumi.PhxAccel com.nullmoth.NVRM com.nullmoth.NVAccel com.nullmoth.NVRMFB com.nullmoth.NVRMAGDC"
LOG=/var/log/install-combined.log
MODE=install
case "${1:-}" in --check) MODE=check ;; --overlay) MODE=overlay ;; "") ;; -h|--help) sed -n 2,19p "$0"; exit 0 ;; *) echo "unknown option $1"; exit 2 ;; esac

say() { printf '%s\n' "$*" | tee -a "$LOG"; }
FAILED=0; fail() { say "  ✗ $*"; FAILED=1; }
die() { say "  ✗ $*"; say "Stopped. Log: $LOG"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
: >> "$LOG"; say "== install-combined $(date) ($MODE)"

# ------------------------------------------------------------------------------ 1. checks
say "== checks"
(cd "$HERE" && shasum -a 256 -c MANIFEST.sha256 --quiet) || fail "payload files do not match MANIFEST.sha256 (rebuild it)"
ver=$(sw_vers -productVersion); case "$ver" in 26.*) say "  ✓ macOS $ver" ;; *) fail "macOS $ver: nullarc runs on Tahoe 26 only" ;; esac
[ "$(uname -m)" = x86_64 ] || fail "x86_64 only"
args=$(sysctl -n kern.bootargs 2>/dev/null || true)
for a in amfi=0x80 amfi_get_out_of_my_way=0x1 phxdebug=1; do
    case " $args " in *" $a "*) say "  ✓ boot-arg $a" ;; *) fail "boot-arg $a missing from this boot (prime-select sets it; restart first)" ;; esac
done
grep -q "status: enabled" <<<"$(csrutil status)" && fail "SIP is on (OpenCore csr-active-config 7F0A0000)" || say "  ✓ SIP relaxed"
IOR=$(ioreg -l -w0)
grep -q '"phx-build"' <<<"$IOR" && say "  ✓ PhxBringup is running" || fail "PhxBringup.kext is not running: add payload/nullarc/EFI/OC/Kexts/PhxBringup.kext to OpenCore and restart"
grep -qE '"vendor-id" = <de100000>' <<<"$(ioreg -r -c IOPCIDevice -d 1)" && say "  ✓ NVIDIA GPU present" || fail "no NVIDIA GPU on PCI (BIOS GPU mode set to integrated only?)"
grep -qE '"compatible" = <[^>]*"pci1002,(15bf|15c8|1900|164e)"' <<<"$IOR" && say "  ✓ Radeon 780M/760M present" || fail "no Radeon 780M/760M on PCI (BIOS GPU mode set to discrete only? use that with NullMoth alone)"
[ -f "$HERE/nullmoth/pkgroot/install.sh" ] && [ -d "$HERE/nullarc/Library/Extensions/PhxAccel.kext" ] && [ -f "$HERE/combined/NVMTLDriver" ] \
    || fail "payload incomplete"
[ $FAILED = 0 ] || die "fix the items marked ✗"
[ $MODE = check ] && { say "All checks passed; nothing changed (--check)."; exit 0; }

overlay() {
    say "== combined plugin, Radeon Vulkan driver, allow list"
    local B="$GB/NVMTLDriver.bundle/Contents/MacOS"
    [ -f "$B/NVMTLDriver" ] || die "NullMoth's plugin is not installed ($B)"
    [ -f "$B/NVMTLDriver.nullmoth" ] || cp -p "$B/NVMTLDriver" "$B/NVMTLDriver.nullmoth"   # NullMoth's own build, for uninstall
    install -m 755 -o root -g wheel "$HERE/combined/NVMTLDriver" "$B/NVMTLDriver.new"; mv -f "$B/NVMTLDriver.new" "$B/NVMTLDriver"
    codesign --force --sign - "$GB/NVMTLDriver.bundle" >/dev/null 2>&1; codesign --verify --strict "$GB/NVMTLDriver.bundle" || die "plugin signature"
    install -m 644 -o root -g wheel "$HERE/nullarc/nvmtl/radeon_icd.json" "$GB/nvmtl/radeon_icd.json"
    install -m 755 -o root -g wheel "$HERE/nullarc/nvmtl/libvulkan_radeon.dylib" "$GB/nvmtl/libvulkan_radeon.dylib"
    codesign --force --sign - "$GB/nvmtl/libvulkan_radeon.dylib" >/dev/null 2>&1 || true
    install -m 644 -o root -g wheel "$HERE/combined/nvmtl-allow.txt" "$GB/nvmtl-allow.txt"
    chmod -R go-w,a+rX "$GB/NVMTLDriver.bundle" "$GB/nvmtl"
    sudo -u _windowserver /bin/test -r "$GB/nvmtl-allow.txt" || die "WindowServer cannot read the allow list"
    say "  ✓ overlay in place"
}
if [ $MODE = overlay ]; then overlay; say "Done. Restart (or log out) for running apps to pick it up."; exit 0; fi

# ------------------------------------------------------------------------------ 2. standalone nullarc links
for n in NVMTLDriver.bundle nvmtl; do
    if [ -L "$GB/$n" ] && [[ "$(readlink "$GB/$n")" == *PhxGPU* ]]; then rm -f "$GB/$n"; say "  removed standalone nullarc link $GB/$n"; fi
done

# ------------------------------------------------------------------------------ 3. kexts + NullMoth's installer
say "== PhxAccel.kext -> $EXT"
rm -rf "$EXT/PhxAccel.kext"; ditto "$HERE/nullarc/Library/Extensions/PhxAccel.kext" "$EXT/PhxAccel.kext"
chown -R root:wheel "$EXT/PhxAccel.kext"; chmod -R go-w "$EXT/PhxAccel.kext"
say "== NullMoth's installer (official package, unmodified)"
set +e +o pipefail
(cd "$HERE/nullmoth/pkgroot" && bash ./install.sh) 2>&1 | tee -a "$LOG"; rc=${PIPESTATUS[0]}
set -e -o pipefail
[ "$rc" = 0 ] || die "NullMoth's installer stopped (exit $rc; it restores its own backup); see above"

# ------------------------------------------------------------------------------ 4. one collection with both drivers
say "== Auxiliary kernel collection"
mkdir -p "$G"; cp "$HERE/nullarc/gpu/kinst.sh" "$G/kinst.sh"; chmod 755 "$G/kinst.sh"
have_all() { local ins b; ins=$(kmutil inspect -a x86_64 -A "$KC" 2>/dev/null || true); for b in $WANT; do grep -q "^$b[[:space:]]" <<<"$ins" || { echo "$b"; return 1; }; done; }
if miss=$(have_all); then say "  ✓ every driver is in the collection"
else
    say "  $miss missing: rebuilding the collection from $EXT with nullarc's kinst.sh"
    BK="$G/backup" "$G/kinst.sh" 2>&1 | tee -a "$LOG" || true      # judged by the check below, not by its exit code
    miss=$(have_all) || die "$miss is still not in $KC (backup in $G/backup)"
    say "  ✓ every driver is in the collection"
fi

# ------------------------------------------------------------------------------ 5. overlay
overlay

# ------------------------------------------------------------------------------ 6. nullarc bring-up, combined mode
say "== nullarc bring-up -> $G (combined mode)"
mkdir -p "$G/phxctl" "$G/fw" "$G/backup"
for f in phxboot.sh full.sh bringup5.sh kinst.sh; do install -m 755 "$HERE/nullarc/gpu/$f" "$G/$f"; done
install -m 755 "$HERE"/nullarc/gpu/phxctl/* "$G/phxctl/"; install -m 644 "$HERE"/nullarc/gpu/fw/*.bin "$G/fw/"
chown -R root:wheel "$G"
rm -f "$G/phxboot-off" /var/db/phxboot.pending
touch "$G/phxboot-combined" "$G/phxboot-m2"            # combined allow-list handling; WindowServer on the 780M
install -m 644 -o root -g wheel "$HERE/nullarc/gpu/local.phxboot.plist" /Library/LaunchDaemons/local.phxboot.plist

# ------------------------------------------------------------------------------ 7. prime-select
say "== prime-select"
mkdir -p /usr/local/bin
install -m 755 "$HERE/prime-select/prime-select" /usr/local/bin/prime-select
install -m 755 "$HERE/prime-select/prime-run" /usr/local/bin/prime-run
install -m 644 -o root -g wheel "$HERE/prime-select/local.prime-select.apply-apps.plist" /Library/LaunchAgents/local.prime-select.apply-apps.plist
/usr/local/bin/prime-select on-demand 2>&1 | tee -a "$LOG" || die "prime-select could not update OpenCore's config (run: sudo prime-select on-demand --efi /Volumes/EFI/EFI)"

say ""
say "Installed. Restart. After the restart:"
say "  prime-select query                 both drivers loaded, '780M ready: yes', card 0/1 listed"
say "  prime-run /Applications/X.app      start one app on the RTX 4060"
say "  sudo prime-select app <process> nvidia   keep an app on the RTX 4060"
say "Turn on automatic login (System Settings -> Users & Groups): the login window can be black on the GPU path."
