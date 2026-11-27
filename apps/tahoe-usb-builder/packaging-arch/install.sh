#!/bin/bash
# Installs Tahoe USB Builder (Arch) for your user (no root needed): ~/.local/bin + app menu entry.
set -e
D=$(cd "$(dirname "$0")" && pwd)
install -Dm755 "$D/tahoe-usb-builder-arch" "$HOME/.local/bin/tahoe-usb-builder-arch"
install -Dm644 "$D/icon.png" "$HOME/.local/share/icons/hicolor/256x256/apps/tahoe-usb-builder-arch.png"
sed "s#^Exec=.*#Exec=$HOME/.local/bin/tahoe-usb-builder-arch#" "$D/tahoe-usb-builder-arch.desktop" | install -Dm644 /dev/stdin "$HOME/.local/share/applications/tahoe-usb-builder-arch.desktop"
command -v update-desktop-database >/dev/null && update-desktop-database "$HOME/.local/share/applications" || true
command -v pkexec >/dev/null || echo "! pkexec (polkit) is missing — install it first"
echo "✓ Installed. Open \"Tahoe USB Builder (Arch)\" from your app menu, or run: tahoe-usb-builder-arch"
