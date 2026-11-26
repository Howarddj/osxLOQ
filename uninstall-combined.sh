#!/bin/bash
# uninstall-combined.sh — remove the combined driver. Run with sudo from the payload folder, then restart.
#   NullMoth's own uninstall.sh removes the NVIDIA kexts, plugin and Vulkan files (and rebuilds the collection);
#   this script then removes nullarc's PhxAccel, bring-up and Radeon Vulkan files, prime-select, and rebuilds the
#   collection once more. Your OpenCore config keeps its boot-args (remove nvmultigpu=1 by hand if you like);
#   PhxBringup.kext stays in the EFI and does nothing without PhxAccel.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
G=/Users/Shared/gpu; GB=/Library/GPUBundles
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
echo "== NullMoth's uninstaller"
(cd "$HERE/nullmoth/pkgroot" && bash ./uninstall.sh) || echo "  ! NullMoth's uninstaller reported a problem; continuing with nullarc's parts"
echo "== nullarc"
launchctl bootout system /Library/LaunchDaemons/local.phxboot.plist 2>/dev/null || true
rm -f /Library/LaunchDaemons/local.phxboot.plist
rm -rf /Library/Extensions/PhxAccel.kext
rm -f "$GB/nvmtl/radeon_icd.json" "$GB/nvmtl/libvulkan_radeon.dylib" "$GB/nvmtl/nmx-ready"
[ -x "$G/kinst.sh" ] && BK="$G/backup" "$G/kinst.sh" || echo "  ! rebuild the Auxiliary kernel collection by hand (kmutil create ... --repository /Library/Extensions)"
rm -f "$G/phxboot-combined" "$G/phxboot-m2"; touch "$G/phxboot-off"
echo "== prime-select"
rm -f /usr/local/bin/prime-select /usr/local/bin/prime-run /Library/LaunchAgents/local.prime-select.apply-apps.plist
rm -rf "/Library/Application Support/prime-select"
echo "Removed. Restart."
