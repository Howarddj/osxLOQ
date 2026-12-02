# osxLOQ Setup

One window for the Linux side of macOS Tahoe on the Ryzen 7 7840HS / Radeon 780M laptop. It replaces OpenCore Setup
and the two Tahoe USB Builders (Arch and generic).

```sh
unzip osxloq-setup.zip && cd osxloq-setup && ./install.sh
```

Then open **osxLOQ Setup** from your app menu. It runs on any Linux with pacman, apt, dnf or zypper (Arch, Manjaro,
CachyOS, Debian, Ubuntu, Mint, Pop!_OS, Fedora, openSUSE, …): the distribution is read from `/etc/os-release`, and
missing tools are installed with its package manager. Steps that need root ask for your password through polkit.

## Steps

**This laptop**
1. **System check**: the tools every step needs (installed for you), the CPU, both GPUs, the Wi-Fi card and the EFI.
2. **ACPI tables**: dumps this laptop's ACPI tables and compiles SSDT-EC, SSDT-USBX, SSDT-CPUR and SSDT-ALS0.
3. **OpenCore**: previews, then copies the kexts and SSDTs into your EFI and updates config.plist (AMD patches with your
   core count, kext order, nullarc settings, Realtek RTL8852BE Wi-Fi when you have that card). A full backup of the EFI
   goes to your home folder first.

**Installer USB**
4. **macOS version**: Apple's Tahoe full installers (26.6.2 by default, the version nullarc is tested on).
5. **Stick EFI**: the stick boots a copy of this EFI, normally the one step 3 prepared. It is checked first: AMD patches
   with your core count, Lilu, VirtualSMC and every enabled kext present (✗ blocks the build), plus what the drivers need
   after the install (! warnings). An EFI that only boots Linux can't start the macOS installer.
6. **USB stick**: 32 GB or bigger; internal and system disks can't be picked.
7. **Build**: type ERASE, then the stick is written (about 20 GB of downloads, resumable). Optionally it also gets the
   **osxLOQ Post-Install** app (*Get from GitHub*, which needs `gh` logged in, or the `osxLOQ-postinstall-<commit>`
   artifact from the osxLOQ Actions tab): run in the stick's recovery after the install, it stages the GPU drivers for
   the first boot and sets up the Realtek Wi-Fi. *Install steps* shows INSTALL-FROM-RECOVERY.txt.

**Restore EFI backup** puts a backup from step 3 back.

## Appearance

The window follows your desktop: light or dark mode, the accent colour and your fonts, live. `osxloq-setup --appearance`
prints what it found.

## Notes

- The kits are unpacked to `~/.local/share/osxloq-setup/kit-2.4.0/` (`opencore/` and `tahoe/`) and refreshed when the
  app's copy changes. Your compiled SSDTs and downloads stay there between runs.
- Without the window: `osxloq-setup --check-efi /efi/EFI` runs the Stick EFI check; the kits' scripts work on their own
  (`opencore-kit/install-into-efi.sh`, `tahoe-kit/make-tahoe-usb.sh` in github.com/Howarddj/osxLOQ).
- `osxloq-setup --check-python` shows whether the system python3 can read plists (the kits need it).
- Built for x86-64 Linux; needs glibc 2.35 or newer.

## Root-only EFI partitions and sudo

Run the app as yourself, not with sudo. Many distributions mount the EFI partition so that only root can read it
(`umask=0077`). The app then asks for your password once (polkit, the same prompt as for installs) and makes a private
copy of what it checks — OpenCore's config, kexts, drivers, SSDTs and the boot loader — in a folder only you can read;
nothing on the EFI changes, installs and stick builds still use the real EFI, and the copy is deleted when the app
closes. Started with sudo or pkexec anyway, the app still follows your desktop's light/dark mode and theme.

## Updates

*Updates* (in the sidebar) checks GitHub for:

- **a newer osxLOQ Setup.** The app also checks when it starts (turn this off on the Updates page); a new version is
  offered in a dialog with its release notes: *Update now*, *Later* or *Skip this version*. The download is checked
  against the SHA-256 GitHub publishes for the release, installed for your user with its `install.sh`, and the app
  restarts. A release without a published hash is not installed. Releases are the `apps-v*` tags of
  Howarddj/osxLOQ.
- **newer kexts in your EFI.** Every kext in `EFI/OC/Kexts` is compared with the newest release of its project
  (`opencore-kit/updates.json`). *Update selected* downloads the RELEASE zips, checks the hash where the release
  publishes one and that each kext is the same bundle as yours, saves the whole EFI to `~/EFI-backup-<date>.tar.gz`
  (Restore EFI backup lists it), replaces the kexts and runs the EFI check: if anything new is wrong (a plugin your
  config enables that the new version dropped, say), the backup goes straight back. Kexts osxLOQ supplies itself
  (PhxBringup, AMFIPass, the Realtek Wi-Fi kexts, your USB map) are never replaced from upstream.
- **the graphics driver and other pinned components.** nullarc (Radeon 780M) and NullMoth (RTX 4060), the Realtek
  Wi-Fi driver, the Partition Manager and OpenCore: new releases, and the commits since the version osxLOQ uses
  (fixes usually land there first). Reported only: the graphics package is built from both projects with osxLOQ's
  fixes, so a new version reaches you as a new osxLOQ build.

Without a GitHub account, GitHub allows 60 checks an hour per network; answers are cached for 10 minutes and
revalidated with ETags, which don't count. `osxloq-setup --check-updates [EFI folder]` prints the same in a terminal.
