# OpenCore Setup (7840HS): Linux GUI

A single executable for Arch Linux. It contains the whole opencore-7840hs-kit (17 kexts, the ACPI generator, the AMD patches and the config updater) behind a step-by-step window. Nothing else needs to be installed in Python.

## Install

```sh
unzip oc7840hs-setup.zip && cd oc7840hs-setup
./install.sh            # puts it in ~/.local/bin and adds "OpenCore Setup (7840HS)" to the app menu
```

You can also run it in place with `./oc7840hs-setup`. **Run it as your normal user, not with sudo.** Steps that need root show the usual polkit password prompt (`pkexec`). The package needs `polkit`, which every desktop install already has.

## Steps in the app

1. **System check.** Shows your CPU and core count, whether the Radeon 780M is detected, your Wi-Fi card (and which macOS driver it gets: itlwm for Intel, AirPort_RTW89 for the RTL8852BE), the OpenCore EFI it found, Secure Boot state, and any missing packages. *Install missing packages* runs `pacman -S --needed` for `acpica`, `pciutils` and the rest.
2. **ACPI tables.** *Dump & compile SSDTs* reads your laptop's ACPI tables and builds SSDT-EC, SSDT-USBX, SSDT-CPUR and SSDT-ALS0 with iasl. It also shows what it found: LPC bridge, EC, CPUs and trackpad.
3. **Install to EFI.**
   - Pick the EFI folder (the one containing `OC/`) and check the core count, the Wi-Fi options and the nullarc option. *Realtek Wi-Fi* (auto by default) sets up AirPort_RTW89 0.7.1 for an RTL8852BE: the kexts are downloaded during the install, pinned by SHA-256. It's a preview driver, so keep a USB stick with your previous EFI at hand.
   - *Preview changes* shows exactly what would change and writes nothing.
   - *Install into EFI* backs up the whole EFI to `~/EFI-backup-<date>.tar.gz`, copies the kexts and SSDTs, and updates `config.plist`.
4. **Restore backup.** Lists the backups and puts any one back, replacing the current `OC/` folder.

The kit is unpacked to `~/.local/share/opencore-7840hs/kit-1.2.0/` and refreshed whenever the app's bundled copy changes. Your compiled SSDTs (`acpi/out/`) and the Wi-Fi downloads (`wifi/cache/`) stay there between runs.


## Appearance

The window follows your desktop: light or dark mode, the accent colour, and your fonts, and it switches live when you
change them in Settings. It reads them from the desktop portal (GNOME, KDE Plasma and most others), GNOME's settings,
KDE's colour scheme (Breeze, Breeze Dark or any other, with its own colours) and, for a third-party GTK theme, that theme's
colours. `oc7840hs-setup --appearance` prints what it found.

## Notes

- Source: `apps/oc7840hs-setup/` in github.com/Howarddj/osxLOQ; the kit is `opencore-kit/` there. `apps/build-apps.sh` rebuilds all the apps.
- If a step fails with `undefined symbol: XML_GetCurrentByteIndex64`: fixed in 1.1.0 (the app's bundled libraries no longer leak into the programs it starts). `oc7840hs-setup --check-python` shows what the kit's scripts will see.
- Built for x86-64 Linux; it needs glibc 2.35 or newer, which current Arch has.
- On a HiDPI screen the window follows `Xft.dpi` or `GDK_SCALE`.
