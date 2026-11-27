#!/bin/bash
# Build the osxLOQ post-install folder for the Tahoe USB stick (on a Mac, after ./build-combined.sh):
#
#   bash postinstall/build-postinstall.sh   ->  postinstall/dist/osxLOQ/  and  postinstall/dist/osxLOQ-postinstall.tar.gz
#
#   osxLOQ/osxLOQ Post-Install.app   the window (AppKit, x86_64 + arm64, macOS 15+, ad-hoc signed)
#   osxLOQ/postinstall.sh            the recovery-side engine (the app runs it; also usable from Terminal)
#   osxLOQ/firstboot/                the one-shot first-boot LaunchDaemon, its script, the login notice
#   osxLOQ/payload.tar.gz            ./payload from build-combined.sh (tar keeps modes and links; the stick is exFAT)
#   osxLOQ/wifi-kexts.tar.gz         AirPort_RTW89 0.7.1 + Ventura's Wi-Fi stack (opencore-kit/wifi, SHA-256 pinned) + AMFIPass
#   osxLOQ/VERSION, README.txt, SHA256SUMS
# osxLOQ Setup (tahoe-kit/make-tahoe-usb.sh --postinstall) copies the tarball's osxLOQ folder onto the stick's TAHOE partition.
set -euo pipefail
P=$(cd "$(dirname "$0")" && pwd); R=$(dirname "$P")
die() { echo "✗ $*" >&2; exit 1; }
[ "$(uname)" = Darwin ] || die "build this on a Mac (it compiles the app with Xcode's clang)"
[ -f "$R/payload/install-combined.sh" ] && [ -f "$R/payload/MANIFEST.sha256" ] || die "no ./payload: run ./build-combined.sh first"
D=$P/dist; O=$D/osxLOQ; APP="$O/osxLOQ Post-Install.app"; EXE="$APP/Contents/MacOS/osxLOQ Post-Install"
rm -rf "$D"; mkdir -p "$O/firstboot" "$APP/Contents/MacOS" "$APP/Contents/Resources"
VER="$(git -C "$R" rev-parse --short HEAD 2>/dev/null || echo dev) $(date -u +%Y-%m-%d)"

echo "== app"
xcrun clang -fobjc-arc -O2 -arch x86_64 -arch arm64 -mmacosx-version-min=15.0 -Wall -Wno-deprecated-declarations \
    -framework AppKit -o "$EXE" "$P/app/main.m"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>osxLOQ Post-Install</string>
	<key>CFBundleIdentifier</key><string>com.osxloq.postinstall</string>
	<key>CFBundleName</key><string>osxLOQ Post-Install</string>
	<key>CFBundleDisplayName</key><string>osxLOQ Post-Install</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0.0</string>
	<key>CFBundleVersion</key><string>${VER%% *}</string>
	<key>LSMinimumSystemVersion</key><string>15.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>NSAppleEventsUsageDescription</key><string>Asks for an administrator password when not run from recovery.</string>
</dict>
</plist>
EOF
cp "$P/postinstall.sh" "$APP/Contents/Resources/postinstall.sh"
codesign --force --sign - "$APP" && codesign --verify --strict "$APP"
[ "$(lipo -archs "$EXE")" = "x86_64 arm64" ] || die "app is not universal: $(lipo -archs "$EXE")"

echo "== scripts"
install -m 755 "$P/postinstall.sh" "$O/postinstall.sh"
install -m 755 "$P/firstboot/firstboot.sh" "$P/firstboot/report.sh" "$O/firstboot/"
install -m 644 "$P/firstboot/com.osxloq.firstboot.plist" "$P/firstboot/com.osxloq.report.plist" "$O/firstboot/"
for f in "$O"/firstboot/*.plist; do plutil -lint "$f" >/dev/null || die "$f does not lint"; done
/bin/bash -n "$O/postinstall.sh" && /bin/bash -n "$O/firstboot/firstboot.sh" && /bin/bash -n "$O/firstboot/report.sh" \
    || die "a script does not parse under /bin/bash 3.2"

echo "== GPU driver payload"
(cd "$R/payload" && shasum -a 256 -c MANIFEST.sha256 --quiet) || die "./payload does not match its MANIFEST"
COPYFILE_DISABLE=1 tar -C "$R" -czf "$O/payload.tar.gz" payload

echo "== Wi-Fi kexts"
bash "$R/opencore-kit/wifi/fetch-realtek-wifi.sh"
W=$(mktemp -d); mkdir -p "$W/kexts"
cp -R "$R"/opencore-kit/wifi/kexts/*.kext "$R/opencore-kit/wifi/kexts/LICENSE-AirPort_RTW89" "$W/kexts/"
cp -R "$R/opencore-kit/EFI-additions/OC/Kexts/AMFIPass.kext" "$W/kexts/"
COPYFILE_DISABLE=1 tar -C "$W" -czf "$O/wifi-kexts.tar.gz" kexts; rm -rf "$W"

echo "osxLOQ post-install $VER" > "$O/VERSION"
cat > "$O/README.txt" <<'EOF'
osxLOQ Post-Install
===================
Run it in the USB stick's recovery AFTER macOS has finished installing and BEFORE macOS starts for the first time
(OpenCore lists "Macintosh HD" and no "macOS Installer" any more). In recovery: Utilities -> Terminal, then

    "/Volumes/TAHOE/osxLOQ/osxLOQ Post-Install.app/Contents/MacOS/osxLOQ Post-Install" &

or, without the window:

    bash /Volumes/TAHOE/osxLOQ/postinstall.sh

It stages the Radeon 780M + RTX 4060 drivers (nullarc + NullMoth, combined) to install themselves at the first boot,
before the login window, and sets up the Realtek RTL8852BE Wi-Fi (AirPort_RTW89 0.7.1) in your internal OpenCore.
Then restart and boot Macintosh HD through your INTERNAL OpenCore. The first boot restarts once by itself after the
driver install; wait for it before Setup Assistant. A notice at the first login says how it went.
Logs on the new system: /var/log/osxloq-firstboot.log, /var/log/install-combined.log
EOF
(cd "$O" && find . -type f ! -name SHA256SUMS ! -path './osxLOQ Post-Install.app/*' | sed 's#^\./##' | sort | tr '\n' '\0' \
    | xargs -0 shasum -a 256 > SHA256SUMS)
(cd "$O" && shasum -a 256 -c SHA256SUMS --quiet) || die "SHA256SUMS"
COPYFILE_DISABLE=1 tar -C "$D" -czf "$D/osxLOQ-postinstall.tar.gz" osxLOQ
echo "✓ $D/osxLOQ-postinstall.tar.gz ($(du -h "$D/osxLOQ-postinstall.tar.gz" | cut -f1)), $VER"
