# macOS Tahoe 26.6.2 installer USB, made on Linux

Run this on your laptop under Linux. It downloads everything straight from Apple and builds one USB stick that:

- **boots** through a copy of your OpenCore EFI into Apple's Tahoe recovery, and
- **installs exactly 26.6.2** (the version nullarc is tested on) from Apple's full installer package stored on the stick. Recovery's own "Reinstall macOS" button would install the newest Tahoe (26.7.x) instead.

## You need

- A USB stick of **32 GB or more**. It gets erased.
- About **20 GB of downloads**: roughly 1 GB of recovery image plus about 17 GB of full installer. Both go straight onto the stick.
- These packages: `sudo apt install gdisk dosfstools exfatprogs curl parted python3`. On Fedora use `dnf` with the same names; on Arch, `pacman -S gptfdisk dosfstools exfatprogs`.
- Your working OpenCore **EFI folder** (the one with `OC/` and `BOOT/` inside). Your internal EFI is only read, never changed.

## Steps

```sh
cd ~/Downloads/tahoe-usb-kit

# optional: see which Tahoe full installers Apple still serves
python3 fetch_tahoe.py --list

# find the stick (check the SIZE and MODEL columns)
lsblk -o NAME,SIZE,MODEL,TRAN

# build it, e.g. stick = /dev/sdb, OpenCore on this laptop's ESP
sudo ./make-tahoe-usb.sh /dev/sdb /boot/efi/EFI
```

The script shows the disk and asks you to type `ERASE`. Before erasing anything it checks that Apple still serves 26.6.2. It refuses to touch your system disk, a single partition (like `/dev/sdb1`) or a stick under 28 GB. It also refuses an EFI folder whose `BOOT/BOOTx64.efi` is GRUB rather than OpenCore.

If your ESP's `EFI/BOOT` holds GRUB, copy `EFI/OC` into a new folder and add OpenCore's own `BOOT/BOOTx64.efi` from the OpenCore release you use. Then pass that folder.

Then follow **INSTALL-FROM-RECOVERY.txt**. A copy goes on both partitions of the stick.

## What ends up on the stick

| Partition | Contents |
|---|---|
| `OPENCORE` (FAT32, 2 GB) | Your `EFI/` (the copy has `-v` boot-args and nullarc's PhxBringup turned off for the install) plus `com.apple.recovery.boot/` (Apple's Tahoe recovery, checked against Apple's chunklist) |
| `TAHOE` (exFAT, rest) | `InstallAssistant.pkg`, Apple's full 26.6.2 installer, with its size checked against Apple's catalog |

## Files

- `make-tahoe-usb.sh`: partitions the stick, copies the EFI, downloads recovery with OpenCore's official `macrecovery.py` (fetched from acidanthera/OpenCorePkg), then downloads the full installer.
- `fetch_tahoe.py`: reads Apple's software-update catalog and downloads a given version's `InstallAssistant.pkg`. If the download is cut off, run the script again and it resumes. You can also run it on its own, for example `python3 fetch_tahoe.py --version 26.6.2 --out ~/Downloads`.
- `INSTALL-FROM-RECOVERY.txt`: what to do once the stick boots.
