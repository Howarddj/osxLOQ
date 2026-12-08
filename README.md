# nullarc + NullMoth combined, with prime-select for macOS

This package runs **both** GPUs of a Ryzen 7 7840HS laptop under macOS Tahoe:
- the **Radeon 780M**, driven by nullarc, shows the desktop,
- the **RTX 4060 Laptop**, driven by NullMoth, renders the apps you choose.

**`prime-select`** switches between four modes, as nvidia-prime-select did on Linux.

> **Status: not yet run on hardware.** Everything that can be checked without a Mac and the laptop has been checked (see "What was verified" below). The first real boot is the test. Keep a working OpenCore EFI on a USB stick.
>
> **Licence:** NullMoth's code, and the parts of nullarc derived from it, are **PolyForm Noncommercial 1.0.0**. Build and use this for noncommercial purposes only. The payload carries both projects' licence files.

## The modes

| `prime-select …` | What you get | Linux equivalent | BIOS GPU mode |
|---|---|---|---|
| `on-demand` (default) | 780M draws the desktop and runs apps; chosen apps render on the 4060 | PRIME render offload, `prime-run` | Hybrid |
| `igpu` | 780M only, NVIDIA driver off (`-nvoff`) | `prime-select intel` | Hybrid |
| `nvidia` | 4060 only, nullarc off; the panel must be wired to the 4060 | `prime-select nvidia` | **Discrete** (mux) |
| `nvidia-copy` | 4060 renders, frames copied to the 780M's panel (NullMoth `nmhybrid=1` + `NMGopFB`) | reverse PRIME | Hybrid |
| `query` | configured mode (next boot), running mode, both GPUs, app assignments | `prime-select query` | |

A mode change edits OpenCore's `config.plist` and takes effect after a restart, as on Linux.

**Running apps on the 4060 in on-demand mode:**

```sh
prime-run /Applications/Blender.app                # this launch only
sudo prime-select app Blender nvidia               # always (applied at each login)
sudo prime-select app Blender default              # undo
prime-select apply-apps                            # apply the app list now, without logging out
```

App names are the **process (executable) names**, as Activity Monitor shows them: `Resolve`, not "DaVinci Resolve".

**Idle power-off of the 4060** uses NullMoth's `nvrtd3`, which is off unless you set it up. To turn it on, write `NVRTD3RES=<ACPI path of the 4060's power resource>` into `/Library/Application Support/prime-select/prime.conf`, then run `sudo prime-select on-demand` again. NullMoth's 1401 app scan lists the candidate paths.

## Build (on the Mac, once)

```sh
xcode-select --install                 # if the Command Line Tools are missing
./build-combined.sh                    # ~5 min; fetches pinned sources, patches, tests, builds, assembles ./payload
```

The build pins every input by commit and SHA-256:
- NullMoth **v3.1** (45040e9) and `nullmoth-nvidia-3.1.tar.gz`
- nullarc **v0.4.0-alpha** (9dd76b6) and `nullarc-0.4.0-alpha.zip`

It stops if a patch doesn't apply, a test fails, or a built binary is missing a change.

## Install

1. **OpenCore EFI:** put `payload/nullarc/EFI/OC/Kexts/PhxBringup.kext` there. This copy matches the 780M's `0x15BF` ID; the 0.4.0 release still lists only `0x1900`. It needs a Kernel → Add entry, which the opencore-7840hs-kit already adds. Restart.
2. **Check, then install:**
   ```sh
   cd payload
   sudo ./install-combined.sh --check
   sudo ./install-combined.sh
   ```
3. **Restart**, then run `prime-select query`. Expect:
   - both `com.nullmoth.*` and `com.luuumi.*` drivers loaded,
   - `780M ready: yes`,
   - cards 0 and 1 listed.

**Recovery from the OpenCore picker:** add one of these boot-args for a single boot. Or select your USB EFI.
- `-nvoff`: NVIDIA driver off
- `-phxoff`: nullarc's accelerator off
- `-phxbringupoff`: no 780M bring-up at all

**After NullMoth's 1401 app updates its driver,** run `sudo ./install-combined.sh --overlay` to put the combined plugin back.

**Uninstall:** `sudo ./uninstall-combined.sh`, then restart.

## What was verified (without a Mac)

| Check | Result |
|---|---|
| Both patches apply to the pristine upstream sources at the pinned commits | ✓ (`build-combined.sh --stage-only`) |
| PhxAccel compiles for macOS after the patch (clang + MacKernelSDK, all 3 sources) | ✓ 0 errors |
| Names both kexts register (classes, sysctls, boot-args): source sweep and compiled object | 0 shared (unpatched v0.4.0: 57 sysctls, 2 boot-args) |
| NullMoth's own `test_card_select` with 11 new hybrid cases, and `test_gpu_policy` | PASS, original cases unchanged |
| The edited plugin function, compiled with `-Wall -Wextra` against stubbed macOS APIs | 0 warnings |
| prime-select on fake `nvram`/`diskutil`/`ioreg`/PlistBuddy: every mode, no stacked args, SIP bits, NVRAM only when not deleted, app names with spaces, both registry orders | ✓ |
| `NVMTL_CARD` strings fed through NullMoth's real parser | ✓ |
| nullarc's boot script, normal vs combined mode (allow list, ready marker) | ✓ |
| Installer checks: healthy laptop, NVIDIA hidden by BIOS, tampered payload | ✓ |

## Post-install app for the USB stick (`postinstall/`)

**osxLOQ Post-Install.app** runs in the Tahoe USB stick's recovery after macOS has installed and before its first boot:

1. It finds the finished Tahoe install and its Data volume, and stages this package's GPU drivers there with a one-shot
   LaunchDaemon. On the first boot through your internal OpenCore (PhxBringup on) the daemon runs `install-combined.sh`
   before the login window, removes itself and restarts once; a notice at the first login reports the result.
   (Those installers need the running system: recovery cannot build the new system's kernel collection.)
2. If the laptop has a Realtek rtw89 card (RTL8852BE) and the internal OpenCore lacks AirPort_RTW89, it copies the Wi-Fi
   kexts there and makes the driver's own config.plist changes (a native port of its `configure.py`; recovery has no
   Python), keeping a dated backup.

`postinstall/build-postinstall.sh` (on a Mac, after `build-combined.sh`) makes `osxLOQ-postinstall.tar.gz`: the app
(AppKit, universal), `postinstall.sh` (the engine; also runs from Terminal), the first-boot files, the driver payload,
the Wi-Fi kexts and SHA256SUMS. CI builds it on every push (artifact `osxLOQ-postinstall-<commit>`) and tests it
(`ci/test-postinstall.sh`: config parity with the Python + ocvalidate, the recovery stage on fake volumes, every
first-boot path, the window; `ci/test-usb-postinstall.sh`: onto a real exFAT stick image). osxLOQ Setup puts it
on the stick (`--postinstall FILE`, or the Build page; `get-postinstall.sh` downloads the newest build with `gh`), and
INSTALL-FROM-RECOVERY.txt step 6 says when to run it.

## osxLOQ Setup, the Linux app (`apps/`)

One window for the Linux side, on any distribution with pacman, apt, dnf or zypper (`/etc/os-release` decides; missing
tools are installed for you). It replaces OpenCore Setup and the two Tahoe USB Builders.

| Steps | Kit it drives |
|---|---|
| **This laptop**: 1 System check, 2 ACPI tables, 3 OpenCore (kexts, SSDTs, config.plist, Realtek Wi-Fi; EFI backup first) | `opencore-kit/` |
| **Installer USB**: 4 macOS version, 5 Stick EFI, 6 USB stick, 7 Build (optionally with the osxLOQ Post-Install app) | `tahoe-kit/` |

Step 5 checks that the EFI the stick will copy can boot macOS on this laptop (`tahoe-kit/check_efi.py`: AMD patches
with your core count, Lilu, VirtualSMC, every enabled kext present; ✗ blocks the build, warnings cover what the drivers
need later). The kits keep working on their own from a terminal (`opencore-kit/install-into-efi.sh`,
`tahoe-kit/make-tahoe-usb.sh`); `deps.sh`, identical in both, handles the tools for every distribution.

`apps/build-apps.sh` builds `osxloq-setup.zip` (`./install.sh` inside installs it for your user, no root). The *Linux
apps* workflow builds and tests it on every change (`ci/test-apps.sh`: the zip, the window, the unpacked kits, the EFI
check, `deps.sh` on seven distributions; `ci/test-theme.py`: light/dark/accent/KDE/GTK, live) and attaches it to any
published release tagged `apps-v…`. Needs glibc 2.35 or newer. The window follows the desktop's light/dark mode, accent
colour, fonts and GTK or KDE colour theme (`apps/common/systheme.py`).

## OpenCore tools installer (`opencore-kit/octools/`)

A standalone installer for the two OpenCore tools, [opencore-partmgr](https://github.com/Howarddj/opencore-partmgr) and
[opencore-l5p-rgb](https://github.com/Howarddj/opencore-l5p-rgb), for any OpenCore EFI, not only this laptop's. It finds
the ESP with `EFI/OC/OpenCore.efi`, pulls each tool's latest GitHub release (checked against `SHA256SUMS`), copies the
files and adds the config.plist entries, after backing up config.plist. Run it again to update.
Linux: `sudo ./install-octools.sh`. Windows: double-click `Install-OCTools.cmd`. Details are in its README.

## Continuous integration (GitHub's Macs)

`.github/workflows/macos.yml` runs on every push; the Mac build runs only when something it builds or tests changed (macOS minutes cost 10x). **macos-26** (Tahoe, Apple silicon) builds everything with Apple's
toolchain and runs the checks below (a native Intel Mac is no longer tested, to save Actions minutes). The plugin needs
a recent macOS 26 SDK: the 26.5 SDK (Xcode 26.6) builds it, the 26.2 SDK (Xcode 26.3) does not, so build on Tahoe with the newest Xcode 26. The checks:

- `ci/test-built.sh`: plugin is x86_64, minos 15.0, 0 warnings (NullMoth's ceiling), and `dlopen(RTLD_NOW)` succeeds on that
  macOS (under Rosetta on Apple silicon); PhxAccel's libraries and imports resolve against the runner's kernel (`kmutil`);
  PhxBringup carries the Phoenix IDs and a valid signature; the manifest verifies; `install-combined.sh --check` refuses the
  runner (no 780M or 4060) cleanly and changes nothing
- `ci/test-prime-select.sh`: every mode against a scratch config.plist with Apple's PlistBuddy/plutil under `/bin/bash` 3.2,
  query reading each mode back, the per-app list, `NVMTL_CARD` through NullMoth's parser, a real `launchctl` round trip, `prime-run`
- `tools/collision_sweep.sh` on the patched sources and the built PhxAccel
- `ci/test-realtek-wifi.sh` (Ubuntu): the OpenCore kit in `opencore-kit/` with its Realtek RTL8852BE Wi-Fi option
  (AirPort_RTW89 0.7.1) on a scratch EFI built from OpenCore 1.0.8's Sample.plist: pinned downloads, the Kernel -> Add order
  and Block entry the driver needs, OpenCore's `ocvalidate`, a second run changing nothing, `--realtek-wifi no`, an Intel card

The payload each Mac built is attached to the run as an artifact (`osxLOQ-payload-<commit>`, a tarball that keeps file modes), so it can be installed without building.
None of this loads a kext or touches a GPU: the hosted Macs have neither a Radeon nor an NVIDIA card.

## Upstream updates (`.github/workflows/upstream.yml`)

Every Monday at 04:41 UTC `tools/upstream.py` looks for new releases of what osxLOQ is built from (`tools/upstream.json`),
in two tracks:

- **kit**: the kexts in `opencore-kit/EFI-additions` (Lilu, VirtualSMC, VoodooI2C, VoodooPS2, …; RELEASE zips, the same
  bundle only, checked against the SHA-256 GitHub publishes), AirPort_RTW89 and the Partition Manager (their fetch
  scripts' version and SHA-256), PyInstaller
- **graphics**: nullarc and NullMoth (`build-combined.sh`: tag, commit, package and its SHA-256)

Kexts osxLOQ makes or patches itself (PhxBringup, AMFIPass, the USB map) are not touched. A track with something new is
committed to `auto/upstream-<track>` with osxLOQ Setup's patch version bumped, tested with `apps.yml` and `macos.yml`
on that commit and, when both pass, merged into main and released as `apps-v<version>` with the app, `SHA256SUMS` and the
post-install bundle. osxLOQ Setup's update check offers it; `tahoe-kit/get-postinstall.sh` takes the bundle from it.
When a test fails, a pull request is opened instead and nothing ships (a new graphics release usually needs its combined
patch ported first). Run it by hand from the Actions tab (*Upstream updates* → *Run workflow*: one track, or without
releasing). Repository variable `UPSTREAM_AUTO_RELEASE=false` keeps every update to a pull request. Pull requests need
*Settings → Actions → General → Allow GitHub Actions to create and approve pull requests*.

## Not verified: needs the laptop

- That NullMoth 3.1's plugin drives nullarc's 780M as well as nullarc's own 2.4.1-based plugin does. See PORTING.md: four nullarc-only features aren't in 3.1.
- WindowServer on the 780M with a headless 4060 next to it, and apps' frames copied from the 4060 to the 780M's panel.
- Sleep and wake with both drivers loaded, and the `nvrtd3` power-off.
- `nvidia-copy` (NMGopFB): NullMoth itself says it "has not run on a hybrid laptop".

Files: `DESIGN.md` (research and decisions), `PORTING.md` (plugin features still to port), `patches/`, `prime-select/`, `tools/` (rename script, collision sweep, plugin merge).
