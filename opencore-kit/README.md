# OpenCore kexts + ACPI kit for the Ryzen 7 7840HS (Radeon 780M), macOS Tahoe 26.6

Everything runs on **Arch Linux**. The kexts are already in this kit, downloaded from each project's official GitHub release. Your SSDTs are generated and compiled on your own laptop from its own ACPI tables.

## Quick start

```sh
cd efikit
sudo ./acpi/build-acpi.sh            # 1. dump this laptop's ACPI, generate + compile SSDTs → acpi/out/
cat acpi/out/report.txt              #    what it found (LPC, EC, CPUs, trackpad)
sudo ./install-into-efi.sh --dry-run # 2. preview the config changes (nothing written)
sudo ./install-into-efi.sh           # 3. back up the EFI, copy kexts + SSDTs, update config.plist
```

`install-into-efi.sh` finds your EFI through `bootctl`, then tries `/efi`, `/boot` and `/boot/efi`. You can also pass it the EFI folder yourself: `sudo ./install-into-efi.sh /efi/EFI`.

Before it changes anything, it writes a full backup to `~/EFI-backup-<date>.tar.gz`, plus `config.plist.bak-<date>` next to your config. It's safe to run again.

Packages: `acpica` (iasl), `python` and `pciutils`. The scripts offer to install them with pacman if they're missing.

## Kexts (`EFI-additions/OC/Kexts`)

| Kext | Version | Source | Default |
|---|---|---|---|
| Lilu | 1.7.2 | acidanthera/Lilu | on |
| VirtualSMC + SMCBatteryManager | 1.3.8 | acidanthera/VirtualSMC | on |
| ECEnabler | 1.0.6 | 1Revenger1/ECEnabler | on |
| RestrictEvents | 1.1.6 | acidanthera/RestrictEvents | on |
| ForgedInvariant | 1.5.0 | ChefKissInc/ForgedInvariant | on |
| AMFIPass | 1.4.1 | dortania/OpenCore-Legacy-Patcher payloads | on |
| VoodooI2C (+ GPIO, Services, Input) + VoodooI2CHID | 2.9.1 | VoodooI2C/VoodooI2C | on |
| VoodooPS2Controller (keyboard only) | 2.3.7 | acidanthera/VoodooPS2 | on |
| NVMeFix | 1.1.3 | acidanthera/NVMeFix | on |
| USBToolBox + UTBDefault | 1.2.0 | USBToolBox/kext | on, until you make `UTBMap.kext` |
| BrightnessKeys | 1.0.3 | acidanthera/BrightnessKeys | off (nullarc has no backlight control yet) |
| itlwm | 2.3.0 | OpenIntelWireless/itlwm | only if an Intel Wi-Fi card is detected |
| BlueToolFixup | 2.7.2 | acidanthera/BrcmPatchRAM | only with Intel Wi-Fi/Bluetooth |
| AirPort_RTW89 (+ its AirPortRTW89Front, OwlyAirLinkBridge) | 0.7.1 | FranciumOS-org/AirPort_RTW89 | only with a Realtek rtw89 card (RTL8852BE etc.); downloaded by `wifi/fetch-realtek-wifi.sh` |
| IOSkywalkFamily, IO80211FamilyLegacy | 1.2.0, 1.0.0 | dortania/OpenCore-Legacy-Patcher payloads | with AirPort_RTW89 (Ventura's Wi-Fi stack); downloaded |
| PhxBringup | nullarc 0.3.0-alpha | luuumi-dev/nullarc | on, with the Phoenix 780M ID (`1002:15bf`) added |

**Wi-Fi:** the script checks `lspci` and picks the driver for the card it finds:

- **Realtek RTL8852BE** (`10ec:b852`/`b85b`) and the other rtw89 cards: [AirPort_RTW89](https://github.com/FranciumOS-org/AirPort_RTW89) 0.7.1, a port of Linux's rtw89. The card then works from the Wi-Fi menu like a Mac's own. It's a preview: WPA2/WPA3 and Wi-Fi 6 at 80 MHz work on the developer's RTL8852BE; AirDrop/Continuity are not supported and sleep/wake is untested. `install-into-efi.sh` downloads it and Ventura's Wi-Fi stack (IOSkywalkFamily 1.2.0, IO80211FamilyLegacy 1.0.0), pinned by SHA-256 (`wifi/fetch-realtek-wifi.sh`), and `update_config.py` makes the driver's own config changes, using its installer's code unchanged (`wifi/rtw89_configure.py`): the kexts right after Lilu in the order they must load, a Kernel → Block of Apple's IOSkywalkFamily, and `-broadtekp2poff`. AMFIPass, SecureBootModel Disabled and `-amfipassbeta` are already set for nullarc. Force it with `--realtek-wifi yes`, or take it out again with `--realtek-wifi no` (entries switched off, AMFIPass left on). GPL-2.0.
  On the first boot with it, keep your USB stick with the previous EFI at hand: a driver bug can panic the machine. If WPA3 networks misbehave, add `-rtw89nowpa3` to boot-args. `rtw89ctl status` (from the AirPort_RTW89 source) shows the link.
- **MediaTek:** no macOS driver.
- **Intel** AX200/AX210: itlwm, switched on only when an Intel card is found. If you swap one in, run the installer again. For Bluetooth on Tahoe you'll also need IntelBluetoothFirmware v2.5.x from github.com/lshbluesky/IntelBluetoothFirmware/releases; I couldn't download that one here.

**Left out:**
- **WhateverGreen, NootedRed, NootRX:** they conflict with nullarc. The script disables any existing entries.
- **AppleALC:** Tahoe has no AppleHDA, so it does nothing.
- **AppleMCEReporterDisabler:** only needed with MacPro/iMacPro SMBIOS, not MacBookPro16,1.
- **NullEthernet:** its download host is unreachable from here. AirPort_RTW89 or itlwm provides `en0`.

## ACPI (`acpi/`)

`build-acpi.sh` copies this laptop's DSDT, SSDTs and MADT from `/sys/firmware/acpi/tables` and disassembles them with iasl. `gen_ssdts.py` then writes the SSDTs below, and iasl compiles them.

| SSDT | What it does |
|---|---|
| SSDT-EC | Fake `EC` device under your LPC bridge (the device at `_ADR 0x00140003`), which macOS USB power needs. Your real EC (`EC0`) is untouched, so the battery still works. |
| SSDT-USBX | USB power properties |
| SSDT-CPUR | Legacy `Processor` objects, one per enabled CPU in your MADT, with matching IDs. Ryzen 7040 firmware declares CPUs as `ACPI0007` devices, which macOS doesn't use. |
| SSDT-ALS0 | Fake ambient light sensor (skipped if the laptop has a real one) |

Everything added only appears under macOS (`_OSI ("Darwin")`); Linux and Windows see no change. `acpi/out/report.txt` lists the paths found, including your I2C trackpad.

**How it was tested:** I ran it on the ACPI tables of nullarc's reference laptop (Ryzen 7 H 255, same Phoenix platform). It found `\_SB.PCI0.SBRG`, `EC0`, 16 CPUs and the I2C trackpad, and all four SSDTs compiled with 0 errors. (iasl prints 16 warnings for the deliberate legacy `Processor()` keyword.) Loaded together with that laptop's DSDT in ACPICA's emulator, they caused no name clashes and returned "present" only under Darwin.

## Config changes (`update_config.py`)

- **Kernel → Add:** rebuilt in load order, like ProperTree's OC Snapshot. Kexts you have that this kit doesn't know are kept. Entries whose files are gone are dropped.
- **ACPI → Add:** one entry per `.aml` in `EFI/OC/ACPI`. Entries for missing files are disabled.
- **Kernel → Patch:** AMD_Vanilla (AMD-OSX/AMD_Vanilla, covers up to Darwin 25.99) with your physical core count taken from `/proc/cpuinfo`, which should be 8. Override it with `--cores 8`.
  - AMD_Vanilla's `thread_invoke, thread_dispatch` time-panic patch stopped matching in macOS 26.4. It's replaced by the split pair from nullarc's tested Tahoe 26.6.2 config, including laobamac's 26.4+ variant.
  - Your own patches are kept.
- **Kernel → Emulate and Quirks:** `DummyPowerManagement` and `ProvideCurrentCpuInfo` turned on.
- **NVRAM and SecureBootModel:** nullarc's settings: the boot-args, `csr-active-config 7F0A0000` (nullarc's 0x087F plus NullMoth's 0x0A43, which the combined driver package needs), both keys listed in NVRAM → Delete, and SecureBootModel `Disabled`. Skip these with `--no-nullarc`.
- **Not touched:** Booter, UEFI and PlatformInfo. The script prints any settings there that differ from the tested reference, so you can fix them in ProperTree.

## After the first macOS boot

1. Map your USB ports with USBToolBox (it runs on Windows, or in macOS). Put `UTBMap.kext` into `EFI/OC/Kexts` and run the installer again; `UTBDefault` then switches off automatically.
2. Run `ocvalidate` from your OpenCore release (`Utilities/ocvalidate/ocvalidate.linux`) against `config.plist`.
3. Remove `-v` from boot-args once it boots cleanly.

## Partition Manager in the OpenCore picker

`install-into-efi.sh` also adds **Partition Manager** to the OpenCore picker: a GParted-style partition editor built
into OpenCore ([Howarddj/opencore-partmgr](https://github.com/Howarddj/opencore-partmgr), ~225 KB in `EFI/OC/Tools`,
fetched pinned by `partmgr/fetch-partmgr.sh`). Before any OS starts you can create, delete, retype, rename and format
(FAT32) GPT partitions, and **resize FAT32 and ext2/3/4 partitions together with their file systems** (shrinking moves
the data first). It has a graphical UI with mouse support (add OpenCore's `UsbMouseDxe.efi` / `Ps2MouseDxe.efi` if your
firmware has no pointer driver) and a text UI. Changes are queued and written only when you Apply; OpenCore's own
partition is protected. APFS, NTFS, HFS+ and btrfs aren't resized: shrink or grow those from their own OS. Details:
[its README](https://github.com/Howarddj/opencore-partmgr#readme). Leave it out with `--no-partmgr`.

## The OpenCore boot option disappeared

`boot-entry.sh EFI_DIR` checks that the firmware has a boot option for `\EFI\OC\OpenCore.efi` on your ESP and
re-creates it if not (osxLOQ Setup: *Restore boot option* on the OpenCore page). It goes where the stale option was in
the boot order, or first if there was none. The usual cause is booting a USB OpenCore whose config has
`LauncherOption` `Full`: it rewrites the option to point at the stick, and the firmware drops it once the stick is
removed. Sticks built by osxLOQ Setup 2.0.4 or later set `LauncherOption` to `Disabled` on the stick's copy.
