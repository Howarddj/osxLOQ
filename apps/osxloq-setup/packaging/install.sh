#!/bin/bash
# Installs osxLOQ Setup for your user (no root needed): ~/.local/bin + app menu entry.
# It replaces OpenCore Setup (oc7840hs-setup) and the Tahoe USB Builders: their menu entries and binaries are removed.
set -e
D=$(cd "$(dirname "$0")" && pwd)
install -Dm755 "$D/osxloq-setup" "$HOME/.local/bin/osxloq-setup"
install -Dm644 "$D/icon.png" "$HOME/.local/share/icons/hicolor/256x256/apps/osxloq-setup.png"
sed "s#^Exec=.*#Exec=$HOME/.local/bin/osxloq-setup#" "$D/osxloq-setup.desktop" \
    | install -Dm644 /dev/stdin "$HOME/.local/share/applications/osxloq-setup.desktop"
for old in oc7840hs-setup tahoe-usb-builder tahoe-usb-builder-arch; do
    if [ -e "$HOME/.local/bin/$old" ] || [ -e "$HOME/.local/share/applications/$old.desktop" ]; then
        rm -f "$HOME/.local/bin/$old" "$HOME/.local/share/applications/$old.desktop" \
              "$HOME/.local/share/icons/hicolor/256x256/apps/$old.png"
        echo "  removed $old (replaced by osxLOQ Setup)"
    fi
done
command -v update-desktop-database >/dev/null && update-desktop-database "$HOME/.local/share/applications" || true
command -v pkexec >/dev/null || echo "! pkexec is missing: install polkit (Arch/Fedora/openSUSE) or pkexec (Debian/Ubuntu)"
echo "✓ Installed. Open \"osxLOQ Setup\" from your app menu, or run: osxloq-setup"
