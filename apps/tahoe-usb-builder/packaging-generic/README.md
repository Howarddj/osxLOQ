# Tahoe USB Builder (Linux edition)

This is a single executable for building a bootable **macOS Tahoe installer USB** for an OpenCore hackintosh. The Linux Tahoe USB kit is built into it, and you don't need to install any Python packages.

## Install

```sh
unzip tahoe-usb-builder.zip && cd tahoe-usb-builder
./install.sh       # adds "Tahoe USB Builder" to your app menu (no root needed)
```

You can also run it in place with `./tahoe-usb-builder`. **Run it as your normal user, not with sudo.** When the stick is built you get the usual polkit password prompt.

## Steps in the app

1. **Tools.** Checks for gdisk, dosfstools, exfatprogs, parted, curl and python. *Install missing* uses whichever package manager it finds: apt, dnf, zypper or pacman.
2. **macOS version.** *Load list from Apple* shows every Tahoe full installer Apple still serves. The default is **26.6.2**, the version nullarc is tested on.
3. **OpenCore EFI.**
   - Pick the folder that contains `OC/` and `BOOT/`. Buttons list the ESPs currently mounted.
   - `OC/` and `BOOT/` are copied to the stick.
   - `BOOT/BOOTx64.efi` must be OpenCore's. The app says so if it finds GRUB or another loader there. If that happens on Arch, use the Arch edition.
4. **USB stick.** Lists the disks. Anything that isn't USB or removable, is a system disk, or is under 32 GB is greyed out and can't be picked.
5. **Build.**
   - Type `ERASE` to confirm.
   - The stick gets OpenCore plus Apple's recovery (2 GB FAT32) and Apple's full installer (the rest).
   - Live progress shows each stage and the download speed and time left. The laptop is kept awake while it runs.
   - When it finishes, it shows the install-from-recovery steps.

About 20 GB is downloaded, straight from Apple. If a download is interrupted, it resumes when you build again. The app checks that Apple still serves the version you picked **before** it erases anything.

The kit is unpacked to `~/.local/share/tahoe-usb-builder/` and refreshed whenever the app's bundled copy changes. Source: `apps/tahoe-usb-builder/` in github.com/Howarddj/osxLOQ (`apps/build-apps.sh` rebuilds it). It's built for x86-64 and needs glibc 2.35 or newer.



## osxLOQ Post-Install on the stick (optional)

On the Build page, *osxLOQ post-install* takes the bundle `osxLOQ-postinstall.tar.gz` from the osxLOQ build (*Get from
GitHub* downloads the newest one with `gh`, which must be logged in; or download the artifact `osxLOQ-postinstall-<commit>`
from the repository's Actions tab). It goes on the stick's TAHOE partition as `osxLOQ/`. After macOS has installed, and
before its first boot, run *osxLOQ Post-Install* from the stick's recovery (INSTALL-FROM-RECOVERY.txt, step 6): it stages
the Radeon 780M + RTX 4060 drivers to install themselves at the first boot and sets up the Realtek Wi-Fi in your internal
OpenCore. From a terminal: `sudo ./make-tahoe-usb.sh /dev/sdX [EFI] 26.6.2 --postinstall ~/Downloads/osxLOQ-postinstall.tar.gz`.

## Appearance

The window follows your desktop: light or dark mode, the accent colour, and your fonts, and it switches live when you
change them in Settings. It reads them from the desktop portal (GNOME, KDE Plasma and most others), GNOME's settings,
KDE's colour scheme (Breeze, Breeze Dark or any other, with its own colours) and, for a third-party GTK theme, that theme's
colours. `tahoe-usb-builder --appearance` prints what it found.

## If "Load list from Apple" fails with `undefined symbol: XML_GetCurrentByteIndex64`

Fixed in 1.0.1. Before that, the programs the app started inherited the app's own bundled libraries (PyInstaller points
`LD_LIBRARY_PATH` at them), so your system `python3` loaded an older libexpat and could not read Apple's catalog. A terminal
opened from Steam, umu/Proton or a Flatpak does the same, and the kit's scripts now clear those variables themselves too.
To check what the kit will see:

```sh
tahoe-usb-builder --check-python      # prints: python3 OK, expat …
```

If that still fails, your system Python and expat are out of step: update your system (`sudo pacman -Syu`, `sudo apt full-upgrade`, `sudo dnf upgrade`).
