#!/bin/bash
# CI (needs root: sudo): osxLOQ Setup with a root-only ESP, and started with sudo.
#   sudo ci/test-root.sh <repo root> <desktop user>      (Xvfb; the desktop user is a normal account, e.g. the CI runner)
# 1. read-efi.sh copies OC (without Resources) and BOOT from a root-only EFI into a folder the user owns; the ESP is
#    unchanged
# 2. the app, run as the desktop user, finds the EFI root-only and reads it through pkexec (here: a pkexec that uses
#    sudo); the Stick EFI check runs on that copy and passes; actions keep the real path
# 3. the app run with sudo follows the desktop user's appearance: gsettings/gdbus answer differently for root and for
#    the user (as the user only on their session bus), KDE colours from the user's kdeglobals, the desktop's name from
#    the user's own session process (sudo drops XDG_CURRENT_DESKTOP)
set -uo pipefail
R=$(cd "${1:-.}" && pwd); U=${2:?desktop user}
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
UID_=$(id -u "$U"); UHOME=$(getent passwd "$U" | cut -d: -f6)
T=$(mktemp -d /tmp/root-test.XXXXXX); chmod 755 "$T"; trap 'pkill -u "$U" -f osxloq-fake-session 2>/dev/null; rm -rf "$T"' EXIT
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
PY=${PYTHON:-python3}

# a kit-prepared EFI on a root-only "ESP"
OCZ=${OC_CACHE:-$T}/OpenCore-1.0.8-RELEASE.zip
[ -f "$OCZ" ] || curl -fsSL --retry 3 -o "$OCZ" https://github.com/acidanthera/OpenCorePkg/releases/download/1.0.8/OpenCore-1.0.8-RELEASE.zip
ESP="$T/esp"; E="$ESP/EFI"; mkdir -p "$E/OC/Kexts" "$E/OC/ACPI" "$E/OC/Resources/Image" "$E/BOOT"
unzip -p "$OCZ" Docs/Sample.plist > "$E/OC/config.plist"; : > "$E/OC/OpenCore.efi"; : > "$E/OC/ACPI/SSDT-EC.aml"
unzip -p "$OCZ" X64/EFI/BOOT/BOOTx64.efi > "$E/BOOT/BOOTx64.efi"; head -c 3000000 /dev/zero > "$E/OC/Resources/Image/big.icns"
cp -R "$R"/opencore-kit/EFI-additions/OC/Kexts/* "$E/OC/Kexts/"
python3 "$R/opencore-kit/update_config.py" "$E" --cores 8 --realtek-wifi no --intel-wifi no >/dev/null || bad "prepare the EFI"
python3 -c "import plistlib,sys; p=sys.argv[1]; c=plistlib.load(open(p,'rb')); c['PlatformInfo']['Generic']['SystemProductName']='MacBookPro16,1'; plistlib.dump(c,open(p,'wb'))" "$E/OC/config.plist"
chown -R root:root "$ESP"; chmod -R go-rwx "$ESP"; chmod 711 "$T"
printf 'vendor_id\t: AuthenticAMD\ncpu cores\t: 8\n' > "$T/cpuinfo"; chmod 644 "$T/cpuinfo"
before=$(cd "$ESP" && find . -type f -exec sha256sum {} + | sort | sha256sum)

echo "== 1. read-efi.sh"
D=$(sudo -u "$U" mktemp -d /tmp/osxloq-efi-test.XXXXXX)
o=$(bash "$R/tahoe-kit/read-efi.sh" "$E" "$D" "$U" 2>&1) && ok "read-efi.sh: $o" || bad "read-efi.sh" "$o"
[ "$(stat -c %U "$D/OC/config.plist")" = "$U" ] && sudo -u "$U" test -r "$D/OC/config.plist" && ok "the copy belongs to $U and is readable" || bad "copy ownership"
[ -f "$D/BOOT/BOOTx64.efi" ] && [ ! -e "$D/OC/Resources" ] && ok "OC and BOOT copied, OC/Resources left out" || bad "copied set"
sudo -u "$U" test -r "$E/OC/config.plist" && bad "the test ESP should be root-only" || ok "the ESP itself stays root-only"
[ "$(cd "$ESP" && find . -type f -exec sha256sum {} + | sort | sha256sum)" = "$before" ] && ok "nothing on the ESP changed" || bad "ESP changed"
rm -rf "$D"

# the desktop user's session: fake gsettings/gdbus that answer per user; the user's session bus socket path
mkdir -p "$T/bin"
cat > "$T/bin/gsettings" <<EOF
#!/bin/bash
if [ "\$(id -u)" = "$UID_" ] && [ "\$DBUS_SESSION_BUS_ADDRESS" = "unix:path=/run/user/$UID_/bus" ] && [ "\$HOME" = "$UHOME" ]; then
  case "\$3" in color-scheme) echo "'prefer-dark'";; accent-color) echo "'purple'";; gtk-theme) echo "'Adwaita'";; font-name) echo "'DejaVu Sans 11'";; *) echo "No such key";; esac
else
  case "\$3" in color-scheme) echo "'default'";; gtk-theme) echo "'Adwaita'";; *) echo "No such key";; esac
fi
EOF
printf '#!/bin/sh\nexit 1\n' > "$T/bin/gdbus"          # no portal: gsettings decides
cat > "$T/bin/pkexec" <<'EOF'
#!/bin/bash
# test pkexec: like the real one, runs the command as root with PKEXEC_UID set
exec sudo -n env PKEXEC_UID="$(id -u)" "$@"
EOF
chmod 755 "$T"/bin/*
mkdir -p "$T/kits"; ln -s "$R/opencore-kit" "$T/kits/opencore"; ln -s "$R/tahoe-kit" "$T/kits/tahoe"
cat > "$T/drive.py" <<'EOF'
import os, sys, time
sys.path[:0] = [os.path.join(os.environ["REPO"], "apps", "common"), os.path.join(os.environ["REPO"], "apps", "osxloq-setup")]
import osxloq_setup as m
mode = sys.argv[1]
app = m.App(); app.update()
def pump(secs, until=lambda: False):
    end = time.time() + secs
    while time.time() < end and not until():
        app.update(); time.sleep(0.05)
if mode == "user":
    efi = os.environ["EFI"]
    app.efi_var.set(efi); app.efi_result = []; app.cores_var.set("8")   # the test EFI is for 8 cores
    app.show("stickefi")
    pump(30, lambda: efi in app.snap and app.efi_result and not app.busy)
    print("SNAP", efi in app.snap)
    print("ROOTONLY", m.root_only(efi))
    print("EFIVAR", app.efi_var.get())
    for lvl, msg in app.efi_result:
        print("RES", lvl, msg)
    app.cleanup()
else:
    t = app.theme
    print("DARK", t.dark); print("ACCENT", t.c["sel"]); print("BG", app.cget("bg")); print("SOURCE", ", ".join(t.a["source"]))
    print("FONT", t.a["font"]); print("KDE", bool(t.a["kde"]))
for i in app.tk.call("after", "info"):
    app.after_cancel(i)
app.destroy()
EOF
chmod 644 "$T/drive.py"

echo "== 2. the app as $U, with the ESP root-only"
o=$(cd "$T" && sudo -u "$U" env -i OSXLOQ_NO_UPDATE_CHECK=1 HOME="$UHOME" PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" REPO="$R" EFI="$E" \
    OSXLOQ_KIT_DIR="$T/kits" CHECK_EFI_CPUINFO="$T/cpuinfo" XDG_CURRENT_DESKTOP=GNOME \
    xvfb-run -a -s "-screen 0 1280x860x24" "$PY" "$T/drive.py" user 2>&1)
grep -q "^ROOTONLY True" <<<"$o" && ok "the app sees the EFI is root-only" || bad "root_only()" "$o"
grep -q "^SNAP True" <<<"$o" && ok "it read the EFI through pkexec (read-efi.sh)" || bad "read through pkexec" "$o"
grep -q "^RES ok .*root-only: read with your password" <<<"$o" && ! grep -q "^RES bad" <<<"$o" \
    && ok "Stick EFI check ran on the copy and passes" || bad "Stick EFI check on the copy" "$(grep '^RES\|Error\|Trace' <<<"$o")"
grep -q "^EFIVAR $E$" <<<"$o" && ok "the EFI path stays the real one (install and build use it)" || bad "EFI path" "$o"

o=$(cd "$T" && sudo -u "$U" env -i OSXLOQ_NO_UPDATE_CHECK=1 HOME="$UHOME" PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" OSXLOQ_KIT_DIR="$T/kits" \
    CHECK_EFI_CPUINFO="$T/cpuinfo" "$PY" "$R/apps/osxloq-setup/osxloq_setup.py" --check-efi "$E" 2>&1); rc=$?
[ $rc = 0 ] && grep -q "root-only: read with your password" <<<"$o" && ok "--check-efi reads the root-only EFI the same way" \
    || bad "--check-efi on a root-only EFI (rc $rc)" "$o"
[ -z "$(find /tmp -maxdepth 1 -name 'osxloq-efi-*' -user "$U" 2>/dev/null)" ] && ok "the private copies are removed afterwards" \
    || bad "copies left in /tmp" "$(find /tmp -maxdepth 1 -name 'osxloq-efi-*' -user "$U")"

echo "== 3. the app started with sudo follows $U's desktop"
# the user's session process carries XDG_CURRENT_DESKTOP; sudo drops it
sudo -u "$U" env XDG_CURRENT_DESKTOP=KDE bash -c 'exec -a osxloq-fake-session sleep 60' & sleep 0.5
mkdir -p "$UHOME/.config"; KG="$UHOME/.config/kdeglobals"; [ -e "$KG" ] && cp "$KG" "$T/kg.bak"
printf '[General]\nColorScheme=BreezeDark\n\n[Colors:Window]\nBackgroundNormal=32,35,38\nForegroundNormal=252,252,252\n\n[Colors:View]\nBackgroundNormal=20,22,24\nForegroundNormal=252,252,252\n\n[Colors:Selection]\nBackgroundNormal=61,174,233\nForegroundNormal=252,252,252\n' > "$KG"
chown "$U": "$KG"
o=$(cd "$T" && env -i OSXLOQ_NO_UPDATE_CHECK=1 HOME=/root PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" REPO="$R" SUDO_UID="$UID_" SUDO_USER="$U" \
    OSXLOQ_KIT_DIR="$T/kits" xvfb-run -a -s "-screen 0 1280x860x24" "$PY" "$T/drive.py" theme 2>&1)
if [ -e "$T/kg.bak" ]; then cp "$T/kg.bak" "$KG"; else rm -f "$KG"; fi
pkill -u "$U" -f osxloq-fake-session 2>/dev/null
grep -q "^KDE True" <<<"$o" && grep -q "^SOURCE .*kdeglobals BreezeDark" <<<"$o" \
    && ok "desktop KDE from $U's session process; colours from $U's kdeglobals" || bad "KDE under sudo" "$o"
grep -q "^DARK True" <<<"$o" && grep -q "^ACCENT #3daee9" <<<"$o" && grep -q "^BG #202326" <<<"$o" \
    && ok "under sudo: $U's dark scheme and accent, not root's defaults" || bad "appearance under sudo" "$o"
grep -q "gsettings color-scheme" <<<"$o" && grep -q "^FONT ('DejaVu Sans', 11)" <<<"$o" \
    && ok "gsettings answered as $U on $U's session bus (dark, font)" || bad "gsettings as the user" "$o"

echo "== root: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
