# Design notes: porting nvidia-prime-select, and combining nullarc with NullMoth

Researched 26 November 2026 against:
- **NullMoth v3.1:** github.com/nullmoth/nvidia-macos-driver, tag v3.1 = 45040e9
- **nullarc v0.4.0-alpha:** github.com/luuumi-dev/nullarc, 9dd76b6, and master 3497d87
- **wildtruc/nvidia-prime-select:** last commit 8fff988, "PROJET CLOSED and ARCHIVED", December 2024

## 1. What nvidia-prime-select does, and where each piece goes on macOS

nvidia-prime-select is a 385-line root shell script with `intel | nvidia | default` modes, plus a zenity GUI. Switching:
- symlinks `/etc/X11/xorg.conf` to `xorg.intel.conf` or `xorg.nvidia.conf`, with the BusIDs taken from `lspci`,
- points `ld.so.conf.d` at NVIDIA's or Mesa's libraries and runs `ldconfig`,
- edits `GRUB_CMDLINE_LINUX` (`nouveau.modeset=0`, blacklist) and runs `grub2-mkconfig`,
- in nvidia mode, installs display-manager hooks that run `xrandr --setprovideroutputsource modesetting NVIDIA-0`. NVIDIA renders and the iGPU scans out: "reverse PRIME".
- After switching, you log out.

Its `offload` mode was never written: the function prints "In test, be patient…" and exits. Offload in its OFFLOAD.md is NVIDIA's `__NV_PRIME_RENDER_OFFLOAD=1` environment variable.

| Linux piece | macOS equivalent used here |
|---|---|
| kernel command line (GRUB) | OpenCore `config.plist` NVRAM → Add → boot-args. Edited in the plist, because OpenCore deletes NVRAM boot-args at boot when NVRAM → Delete lists them, as most configs and the opencore-7840hs-kit do |
| which driver loads (xorg.conf, blacklist) | boot-args `-nvoff` (NullMoth off), `-phxbringupoff` / `-phxoff` (nullarc off), PhxBringup.kext Enabled in Kernel → Add |
| reverse PRIME (xrandr output source) | NullMoth `nmhybrid=1` + `NMGopFB.kext`: WindowServer composites on the NVIDIA GPU and frames are copied into the Radeon's firmware framebuffer. `NMGopFB` lists Phoenix `15BF` |
| PRIME render offload / `__NV_PRIME_RENDER_OFFLOAD` | NullMoth's plugin gives each process one Metal device; `NVMTL_CARD=<n>` or `program=n,*=m` picks the card (with `nvmultigpu=1`). `prime-run` sets it per launch; `prime-select app` per program at login |
| bbswitch (NVIDIA power off) | NullMoth `nvrtd3=1 nvrtd3res=<ACPI path>`: D3cold after 60 s with no client and no lit display |
| log out to apply | restart (kexts and WindowServer's GPU are chosen at boot) |
| GPU mux switching | not possible from macOS: vendor-specific ACPI/WMI/EC methods, usually applied only after a restart. NullMoth's HYBRID-LAPTOPS.md reaches the same conclusion. Set the BIOS GPU mode by hand for `nvidia` |

Card numbers follow registry-ID order, which can change between boots. So per-app choices are stored by **name** (`/Library/Application Support/prime-select/apps.conf`) and turned into `NVMTL_CARD` at each login by a LaunchAgent (`launchctl setenv`). `prime-run` looks the number up at launch.

## 2. What NullMoth already had

- **Hybrid laptops:**
  - the NVIDIA GPU as a headless second Metal device when the panel is on the iGPU ("as on Apple's two-GPU MacBook Pros"),
  - `nmhybrid` levels 1 to 4,
  - `NMIntelFB` and `NMGopFB` panel providers,
  - a per-process policy file `/Library/GPUBundles/nvmtl-gpu-policy.txt`, active only with `nmhybrid`,
  - `tools/hybrid_switch.sh`, which writes NVRAM only.
- **Multi-GPU:**
  - `nvmultigpu=1`: one card per process, `NVAccelPrimary`, `NVMTL_CARD`.
  - Since 3.x it also enumerates `NMXAccel`, the AMD/Intel accelerator class of NullMoth's own NMXGPU test driver. **nullarc's PhxAccel is that same accelerator source**, built with `NMX_ACCEL`.

## 3. Collisions between nullarc 0.4.0 and NullMoth 3.1, and the fixes

| # | Collision | Evidence | Fix |
|---|---|---|---|
| 1 | Same Metal plugin | both accelerators publish `MetalPluginName = ../../../Library/GPUBundles/NVMTLDriver`, class `NVMTLDevice`; all 67 of nullarc's ObjC classes exist in NullMoth's plugin too | **one plugin**: NullMoth 3.1 plus the combined patch (section 4) |
| 2 | 57 kernel sysctls with identical names (`debug.nvaccelfb`, `debug.nvaccel_iop_*`, the VM counters …) | unifdef sweep of both trees; confirmed on the compiled PhxAccel object (71 `_sysctl__debug_nvaccel*` symbols). XNU `sysctl_register_oid_locked` (bsd/kern/kern_newsysctl.c) gives OID_AUTO entries a fresh number and never checks names, so lookups such as `sysctl -w debug.nvaccelfb=1` (display arming) reach whichever kext registered first | every nullarc `nvaccel_*` sysctl → `nmxaccel_*` (`tools/rename_nullarc.py`, 189 edits). A `#define` cannot do it: SYSCTL_* stringify and token-paste the name |
| 3 | Shared boot-args `-nvoff`, `-nvaccelnoheadless` | both kexts parse them; NullMoth's boot guard uses `-nvoff` to stop the NVIDIA driver | nullarc's → `-phxoff`, `-phxaccelnoheadless` |
| 4 | No GPU for WindowServer on a hybrid laptop | `nvmtl_card_nmx_primary`: "an AMD or Intel GPU never takes the primary away from an NVIDIA card", while a headless NVIDIA card refuses WindowServer | the panel GPU is primary when it drives the panel, every NVIDIA card is headless, and nullarc reports the 780M up in this boot. WindowServer stays on it whatever `NVMTL_CARD` says |
| 5 | nullarc's installer replaces NullMoth's plugin | its `install.sh` moves real `/Library/GPUBundles/NVMTLDriver.bundle` and `nvmtl` to a backup and links its own | `install-combined.sh` runs NullMoth's installer, then overlays the combined binary and adds the Radeon Vulkan files to NullMoth's `nvmtl/` |
| 6 | One allow list, two owners | `phxboot.sh` rewrites `nvmtl-allow.txt` at every boot and cuts it to test tools while the 780M is down, which would take Metal away from the 4060 too | combined mode (`/Users/Shared/gpu/phxboot-combined`): the list stays full; the 780M's state goes in `/Library/GPUBundles/nvmtl/nmx-ready`, which counts only when newer than the boot |
| 7 | Arming check reads one switch | the plugin's armed-only rule (`!WindowServer`) read `debug.nvaccelfb` for every GPU | the switch of the GPU in question: `nvaccelfb` (NVIDIA) or `nmxaccelfb` (780M) |
| 8 | Auxiliary kernel collection | both rebuild it from `/Library/Extensions`, but each verifies only its own bundles | the installer checks PhxAccel, NVRM, NVAccel, NVRMFB and NVRMAGDC are all in it, and rebuilds once if not |
| — | Not a collision | Vulkan loader `libvulkan.1.4.362.dylib` is byte-identical in both packages; `NMXAudio.kext` matches class 0x0403 but probes only vendor `0x10DE`; the kernel classes are already renamed by nullarc's `nmx_accel_names.h` (0 NV-named classes in the compiled object) | none; the build checks the loader is still identical |

**SIP:** NullMoth was tested with `0x0A43`, nullarc with `0x087F`. The union is `0x0A7F`, stored as `7F0A0000`. The required boot-args are the union of both READMEs; prime-select keeps them in every mode.

## 4. The combined plugin rules (patches/nullmoth-45040e9-combined.patch)

Pure rules in `plugin/nvmtl_card_select.h`, covered by `tools/test_card_select.c`:
- `nvmtl_display_primary_is_nmx(nmx_count, nmx_headless, nmx_ready, nvidia_count, nvidia_headless)` is true when:
  - there is exactly one NMX GPU,
  - it drives its panel (`debug.nmxaccel_headless` = 0),
  - nullarc's ready marker is newer than the boot,
  - and every NVIDIA card is headless (`debug.nvaccel_headless` = 1), or there is none.
- `nvmtl_card_primary(...)`: with the rule active, the NMX GPU is primary and NVIDIA cards aren't; otherwise NullMoth's behaviour is unchanged.
- `nvmtl_card_windowserver(...)`: WindowServer is accepted on the panel GPU and refused on NVIDIA when the rule is active.

Also in `NVMTLDevice.m`:
- nullarc's 0001 change (WindowServer may use an AMD accelerator that drives its own panel),
- the per-GPU arm switch.

Behaviour on NVIDIA-only machines is unchanged; NullMoth's original test cases pass.

## 5. Why one plugin, and what it leaves out

nullarc's `src/nmplugin` is NullMoth **2.4.1** (05d277d) plus about 560 changed lines in 8 files; its `tools/nvmtl-patches/0001` is only one of those changes. NullMoth 3.1 has since reimplemented most of them, which shows up as 31 small merge conflicts at the same spots:
- shader-cache touching,
- IOSurface host pages,
- static samplers from library AIR,
- the setuid Mesa cache,
- WindowServer completion waits.

Two plugins side by side would need all of this:
- renamed ObjC classes (both bundles load into every Metal process that enumerates both accelerators),
- two incompatible translator versions behind one `/Library/GPUBundles/nvmtl/libnvmtl_translate.dylib`,
- a process-wide `VK_ICD_FILENAMES` that the first plugin to start would set for both,
- nullarc's 2.4.1 plugin having no `nvmultigpu` card logic at all.

One plugin avoids every one of those. The nullarc-only features that 3.1 lacks are listed in PORTING.md.

## 6. Risks, in the order to test them

1. The 3.1 plugin on the 780M: desktop, Safari, a Metal app. Compare with nullarc alone on the same boot setup.
2. WindowServer on the 780M with NullMoth loaded and headless: `prime-select query`, the plugin log lines "nvmultigpu: panel on the AMD/Intel GPU, NVIDIA headless: the panel GPU is primary (WindowServer stays on it)".
3. `prime-run` an app on the 4060; its frames reach the 780M's panel through macOS's cross-GPU copy.
4. Sleep and wake; `nvrtd3` power-off.
5. `nvidia` (BIOS mux) and `igpu` modes; `nvidia-copy` last (untested upstream).
