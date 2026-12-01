# macOS Tahoe 26.6.2 installer USB, made on Linux

Run this on your laptop under Linux (Arch, Debian/Ubuntu, Fedora, openSUSE and their relatives). It downloads everything straight from Apple and from acidanthera's official OpenCore releases, then builds one USB stick that:

- **boots** through a copy of your OpenCore `EFI/OC` into Apple's Tahoe recovery, and
- **installs exactly 26.6.2** (the version nullarc is tested on) from Apple's full installer package stored on the stick. Recovery's own "Reinstall macOS" button would install the newest Tahoe (26.7.x) instead.

## You need

- A USB stick of **32 GB or more**. It gets erased.
- About **20 GB of downloads**: roughly 1 GB of recovery image plus about 17 GB of full installer. Both go straight onto the stick.
- Tools: sgdisk, mkfs.vfat, mkfs.exfat, partprobe, curl, python3. The script offers to install any that are missing with your distribution's package manager (pacman, apt, dnf or zypper; `deps.sh` picks it from `/etc/os-release`).
- An OpenCore EFI that boots macOS on this laptop: prepare it with `opencore-kit` (or osxLOQ Setup) first. `check_efi.py` checks it before anything is erased (AMD patches with your core count, Lilu, VirtualSMC, every enabled kext present); `--ignore-efi-check` overrides.
- Your ESP mounted (usually `/efi`, `/boot` or `/boot/efi`).

## Steps

```sh
cd ~/Downloads/tahoe-usb-kit
chmod +x make-tahoe-usb.sh fetch_tahoe.py

# optional: see which Tahoe full installers Apple still serves
python fetch_tahoe.py --list

# find the stick (check the SIZE, MODEL and TRAN=usb columns)
lsblk -o NAME,SIZE,MODEL,TRAN

# build it. The EFI is found automatically (bootctl, then /efi, /boot, /boot/efi)...
sudo ./make-tahoe-usb.sh /dev/sdX
# ...or point at an EFI folder yourself (one that contains OC/)
sudo ./make-tahoe-usb.sh /dev/sdX /efi/EFI
```

The script shows the disk and asks you to type `ERASE`. Before erasing anything it looks up 26.6.2 in Apple's catalog and does every download that could fail. It refuses to touch:

- the disk holding `/`, `/boot`, `/efi` or swap,
- the disk holding the EFI it's copying from,
- a single partition (`/dev/sdb1`),
- or a stick under 28 GB.

Then follow **INSTALL-FROM-RECOVERY.txt**. A copy goes on both partitions of the stick.

## systemd-boot, GRUB, rEFInd or Limine on your ESP

On most Linux installs, the ESP's fallback loader `EFI/BOOT/BOOTX64.EFI` is usually your Linux boot manager, not OpenCore. The stick needs OpenCore's own loader there. The script detects systemd-boot, GRUB, shim, rEFInd, Limine and Windows Boot Manager. When it finds one of them, it downloads the matching official `OpenCore-x.y.z-RELEASE.zip` and takes `X64/EFI/BOOT/BOOTx64.efi` from it.

"Matching" means the version in the `opencore-version` NVRAM variable, which exists if Linux was booted through OpenCore. Otherwise it uses the latest OpenCore release. Only `EFI/OC` and that loader go onto the stick, never `EFI/systemd`, `EFI/Linux` or anything else on your ESP. Your ESP is only read.

## What ends up on the stick

| Partition | Contents |
|---|---|
| `OPENCORE` (FAT32, 2 GB) | `EFI/OC` (your copy, with `-v` added and nullarc's PhxBringup turned off for the install), `EFI/BOOT/BOOTx64.efi` (OpenCore's) and `com.apple.recovery.boot/` (Apple's Tahoe recovery, checked against Apple's chunklist) |
| `TAHOE` (exFAT, rest) | `InstallAssistant.pkg`, Apple's full 26.6.2 installer, with its size checked against Apple's catalog |

## Files

- `make-tahoe-usb.sh`: finds the EFI, installs missing tools with pacman, partitions the stick, copies OpenCore, downloads recovery with OpenCore's official `macrecovery.py`, then downloads the full installer.
- `fetch_tahoe.py`: reads Apple's software-update catalog and downloads a given version's `InstallAssistant.pkg`. If the download is cut off, run the script again and it resumes. It uses only Python's standard library. You can also run it on its own, for example `python fetch_tahoe.py --version 26.6.2 --out ~/Downloads`.
- `INSTALL-FROM-RECOVERY.txt`: what to do once the stick boots.

## Note for a dual-boot laptop

If you later copy the stick's `EFI` onto the internal ESP, copy **only `EFI/OC`**. Leave `EFI/BOOT/BOOTX64.EFI` and `EFI/systemd` alone, or Linux may stop booting. Add OpenCore as its own UEFI boot entry instead:

```sh
sudo efibootmgr --create --disk /dev/nvme0n1 --part 1 --label OpenCore --loader '\EFI\OC\OpenCore.efi'
```

Change `--disk` and `--part` to match your ESP; `lsblk` shows them.

## OpenCore boots from the stick but lists no macOS

The stick boots a copy of your EFI's config. If that config hides auxiliary entries (`HideAuxiliary`), scans too
little (`ScanPolicy`) or has no HFS+ driver (Apple's recovery image is HFS+), the picker shows no macOS entry. Sticks
built now get those fixed on the stick's copy (`usb_config.py`; OpenHfsPlus.efi comes from the official OpenCore
release). For a stick built before that, fix it in place, without erasing it:

```sh
sudo ./fix-stick.sh /dev/sdX
```

or use *Fix stick's OpenCore* on osxLOQ Setup's USB stick page. Pressing Space in the picker also shows hidden entries.

## Booting the stick removes your OpenCore boot option

If your EFI's config has `Misc → Boot → LauncherOption` set to `Full` or `Short`, OpenCore registers itself as the
firmware's top boot option every time it starts. Started from the stick's copy, it rewrites that option to point at
the stick; when the stick is removed, the firmware drops the option and your internal OpenCore no longer starts.
Sticks built now set `LauncherOption` to `Disabled` on the stick's copy only (your EFI keeps `Full`); `fix-stick.sh`
does the same for an older stick. Start the stick from the firmware's boot menu (F12 on Lenovo). To get the internal
OpenCore back, boot it once from the firmware's boot menu (with `LauncherOption` `Full` it re-registers itself) or
add the option with the `efibootmgr` line above.

## A black screen, then the prohibited sign (no verbose text)

That is Apple's `boot.efi` refusing to start macOS; it happens before the kernel, so `-v` shows nothing. On this
laptop the usual cause is the SMBIOS: macOS 26 only boots as `iMac20,1`, `iMac20,2`, `MacPro7,1`, `MacBookPro16,1`,
`MacBookPro16,2` or `MacBookPro16,4`. Set `PlatformInfo → Generic → SystemProductName` to `MacBookPro16,1` and generate
new serials for it with GenSMBIOS, then rebuild or fix the stick. The Stick EFI check reports an unsupported model, and
AMD_Vanilla patches too old for macOS 26 (a `MaxKernel` below 25).
