#!/bin/bash
# Installs OpenCore Setup for your user (no root needed): ~/.local/bin + app menu entry.
set -e
D=$(cd "$(dirname "$0")" && pwd)
install -Dm755 "$D/oc7840hs-setup" "$HOME/.local/bin/oc7840hs-setup"
install -Dm644 "$D/icon.png" "$HOME/.local/share/icons/hicolor/256x256/apps/oc7840hs-setup.png"
sed "s#^Exec=.*#Exec=$HOME/.local/bin/oc7840hs-setup#" "$D/oc7840hs-setup.desktop" \
    | install -Dm644 /dev/stdin "$HOME/.local/share/applications/oc7840hs-setup.desktop"
command -v update-desktop-database >/dev/null && update-desktop-database "$HOME/.local/share/applications" || true
command -v pacman >/dev/null && ! command -v pkexec >/dev/null && echo "! install polkit:  sudo pacman -S polkit"
echo "✓ Installed. Open \"OpenCore Setup (7840HS)\" from your app menu, or run: oc7840hs-setup"
