#!/bin/bash
# osxLOQ post-install, recovery side. Run from the USB stick's recovery after macOS has finished installing and BEFORE
# its first boot (the "osxLOQ Post-Install" app runs this; it also works on its own from Terminal):
#
#   bash /Volumes/TAHOE/osxLOQ/postinstall.sh                 detect, then prepare (asks before changing anything)
#   bash /Volumes/TAHOE/osxLOQ/postinstall.sh --yes           same, without asking
#   bash /Volumes/TAHOE/osxLOQ/postinstall.sh --detect        print what it found (key=value lines), change nothing
#   options: --target "/Volumes/Macintosh HD"  --gpu yes|no  --wifi auto|yes|no  --esp auto|diskXsY|none
#
# 1. GPU drivers (780M + RTX 4060, the combined nullarc + NullMoth package): staged on the new system's Data volume as
#    /Library/osxLOQ/payload, with a one-shot LaunchDaemon. On the first boot through your internal OpenCore (PhxBringup
#    enabled) it runs install-combined.sh before anyone logs in, restarts once, and removes itself. A notice at the first
#    login says how it went (/var/log/osxloq-firstboot.log). Those installers need the running system (ioreg, kmutil):
#    recovery cannot build the new system's kernel collection, so this is the earliest they can run.
# 2. Realtek Wi-Fi (RTL8852BE and the other rtw89 cards): if the card is in this laptop and the internal OpenCore does
#    not have AirPort_RTW89 yet, its kexts are copied to the internal EFI/OC/Kexts and config.plist gets the driver's
#    own changes (load order after Lilu, Kernel -> Block of IOSkywalkFamily, -broadtekp2poff). A dated backup of
#    config.plist is kept next to it. The kexts load through OpenCore, so Wi-Fi works from the first boot.
#
# Runs under recovery's /bin/bash 3.2 with only what recovery has (PlistBuddy, diskutil, ioreg, ditto, tar).
# Test hooks: OSXLOQ_VOLUMES (folder to scan instead of /Volumes), OSXLOQ_ESP_DIR (a folder used as the mounted internal
# ESP), OSXLOQ_IOREG (command used for ioreg), OSXLOQ_HELPER (the plist helper), OSXLOQ_NOOWN=1 (skip chown/diskutil).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PB=/usr/libexec/PlistBuddy
VOLS=${OSXLOQ_VOLUMES:-/Volumes}
IOREG=${OSXLOQ_IOREG:-ioreg}
APP="$HERE/osxLOQ Post-Install.app"
HELPER=${OSXLOQ_HELPER:-"$APP/Contents/MacOS/osxLOQ Post-Install"}
TARGET=""; GPU=yes; WIFI=auto; ESPARG=auto; MODE=prepare; YES=""
# PCI device IDs (vendor 10ec) AirPort_RTW89 0.7.1 matches, as the OpenCore kit's update_config.py RTW89_IDS
RTW89_IDS="b851 8852 a85a b852 b85b b520 c852 8922 892b 892d 882d 895d"
WIFI_KEXTS="OwlyAirLinkBridge.kext IOSkywalkFamily.kext IO80211FamilyLegacy.kext AMFIPass.kext AirPort_RTW89.kext"

while [ $# -gt 0 ]; do
    case "$1" in
        --detect) MODE=detect ;;
        --yes|-y) YES=1 ;;
        --target) TARGET=$2; shift ;;
        --gpu) GPU=$2; shift ;;
        --wifi) WIFI=$2; shift ;;
        --esp) ESPARG=$2; shift ;;
        -h|--help) sed -n 2,26p "$0"; exit 0 ;;
        *) echo "unknown option $1 (see --help)"; exit 2 ;;
    esac
    shift
done
case "$GPU" in yes|no) ;; *) echo "--gpu takes yes or no"; exit 2 ;; esac
case "$WIFI" in auto|yes|no) ;; *) echo "--wifi takes auto, yes or no"; exit 2 ;; esac

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die()  { printf '✗ %s\n' "$*"; exit 1; }
kv()   { [ "$MODE" = detect ] && printf '%s=%s\n' "$1" "$2"; return 0; }
pbget() { "$PB" -c "Print :$1" "$2" 2>/dev/null; }

# ------------------------------------------------------------------------------ what is on the stick
BUNDLE_OK=yes; MISSING=""
[ -f "$HERE/payload.tar.gz" ] || { MISSING="$MISSING payload.tar.gz"; }
[ -f "$HERE/firstboot/firstboot.sh" ] && [ -f "$HERE/firstboot/com.osxloq.firstboot.plist" ] || MISSING="$MISSING firstboot/"
[ -f "$HERE/wifi-kexts.tar.gz" ] || MISSING="$MISSING wifi-kexts.tar.gz"
[ -x "$HELPER" ] || MISSING="$MISSING helper"
[ -z "$MISSING" ] || BUNDLE_OK="missing:$MISSING"
if [ -f "$HERE/SHA256SUMS" ] && [ -z "$MISSING" ]; then
    (cd "$HERE" && shasum -a 256 -c SHA256SUMS --quiet >/dev/null 2>&1) || BUNDLE_OK="checksum mismatch (copy the osxLOQ folder to the stick again)"
fi
kv bundle "$BUNDLE_OK"; kv version "$(cat "$HERE/VERSION" 2>/dev/null || echo ?)"

# ------------------------------------------------------------------------------ installed macOS volumes
# A system volume (SystemVersion.plist), not its Data half and not this stick; its Data volume is "<name> - Data".
self_vol=$(cd "$HERE/.." && pwd)
targets=()
for v in "$VOLS"/*; do
    [ -d "$v" ] || continue
    case "$v" in *" - Data") continue ;; esac
    [ "$v" = "$self_vol" ] && continue
    f="$v/System/Library/CoreServices/SystemVersion.plist"
    [ -f "$f" ] || continue
    ver=$(pbget ProductVersion "$f"); build=$(pbget ProductBuildVersion "$f")
    data="$v - Data"
    if [ ! -d "$data" ] && [ -z "${OSXLOQ_NOOWN:-}" ]; then
        diskutil mount "$(basename "$v") - Data" >/dev/null 2>&1 || true     # recovery leaves it unmounted at times
    fi
    [ -d "$data" ] || data=""
    state=ready
    [ -n "$data" ] || state="no Data volume (open Disk Utility so it is mounted, or the install is not finished)"
    [ -n "$data" ] && [ -d "$data/macOS Install Data" ] && state="install not finished (keep booting 'macOS Installer' until only Macintosh HD is left)"
    case "$ver" in 26.*) ;; *) state="macOS $ver (this needs Tahoe 26)" ;; esac
    targets+=("$v|$ver|$build|$data|$state")
    kv target "$v|$ver|$build|$data|$state"
done

# ------------------------------------------------------------------------------ Wi-Fi card
card=""
pci=$($IOREG -r -c IOPCIDevice -d 1 2>/dev/null | awk '
    /\+-o /                 { if (v != "") print v, d; v = ""; d = "" }
    /"vendor-id" = </       { match($0, /<[0-9a-f]+>/); x = substr($0, RSTART + 1, 4); v = substr(x, 3, 2) substr(x, 1, 2) }
    /"device-id" = </       { match($0, /<[0-9a-f]+>/); x = substr($0, RSTART + 1, 4); d = substr(x, 3, 2) substr(x, 1, 2) }
    END                     { if (v != "") print v, d }')
while read -r ven dev; do
    [ "$ven" = 10ec ] || continue
    for i in $RTW89_IDS; do [ "$dev" = "$i" ] && card="10ec:$dev"; done
done <<< "$pci"
kv card "${card:-none}"

# ------------------------------------------------------------------------------ internal OpenCore (ESP)
ESP=""; ESPDEV=""
usb_whole=""
if [ -z "${OSXLOQ_ESP_DIR:-}" ]; then
    usb_whole=$(diskutil info "$self_vol" 2>/dev/null | awk -F': *' '/Part of Whole/ {print $2; exit}')
fi
find_esp() {
    if [ -n "${OSXLOQ_ESP_DIR:-}" ]; then ESP=$OSXLOQ_ESP_DIR; ESPDEV=test; return; fi
    [ "$ESPARG" = none ] && return
    local ids id whole mp
    if [ "$ESPARG" != auto ]; then ids=$ESPARG; else ids=$(diskutil list 2>/dev/null | awk '$2 == "EFI" || $3 == "EFI" {print $NF}' | grep '^disk'); fi
    for id in $ids; do
        whole=$(diskutil info "$id" 2>/dev/null | awk -F': *' '/Part of Whole/ {print $2; exit}')
        [ -n "$usb_whole" ] && [ "$whole" = "$usb_whole" ] && [ "$ESPARG" = auto ] && continue     # the stick's own EFI
        mp=$(diskutil info "$id" 2>/dev/null | awk -F': *' '/Mount Point/ {print $2; exit}')
        if [ -z "$mp" ]; then
            mkdir -p "/tmp/osxloq-esp-$id"
            diskutil mount -mountPoint "/tmp/osxloq-esp-$id" "$id" >/dev/null 2>&1 && mp="/tmp/osxloq-esp-$id"
        fi
        if [ -n "$mp" ] && [ -f "$mp/EFI/OC/OpenCore.efi" ] && [ -f "$mp/EFI/OC/config.plist" ]; then ESP=$mp; ESPDEV=$id; return; fi
    done
}
find_esp
CFG=""; PHX=absent; WIFISTATE=absent; SBM=""
if [ -n "$ESP" ]; then
    CFG="$ESP/EFI/OC/config.plist"
    i=0; wifi_on=""; blk=""
    while b=$(pbget "Kernel:Add:$i:BundlePath" "$CFG"); do
        en=$(pbget "Kernel:Add:$i:Enabled" "$CFG")
        case "$b" in
            PhxBringup.kext) [ "$en" = true ] && PHX=enabled || PHX=disabled
                             [ -d "$ESP/EFI/OC/Kexts/PhxBringup.kext" ] || PHX="$PHX, kext missing from Kexts" ;;
            AirPort_RTW89.kext) [ "$en" = true ] && [ -d "$ESP/EFI/OC/Kexts/AirPort_RTW89.kext" ] && wifi_on=1 ;;
        esac
        i=$((i + 1))
    done
    j=0
    while id=$(pbget "Kernel:Block:$j:Identifier" "$CFG"); do
        [ "$id" = com.apple.iokit.IOSkywalkFamily ] && [ "$(pbget "Kernel:Block:$j:Enabled" "$CFG")" = true ] && blk=1
        j=$((j + 1))
    done
    if [ -n "$wifi_on" ] && [ -n "$blk" ]; then WIFISTATE=ready; elif [ -n "$wifi_on" ]; then WIFISTATE="partial (no IOSkywalkFamily block)"; fi
    SBM=$(pbget Misc:Security:SecureBootModel "$CFG")
fi
kv esp "${ESPDEV:-none}|${ESP:-}|phxbringup=$PHX|wifi=$WIFISTATE|securebootmodel=${SBM:-?}"

[ "$MODE" = detect ] && exit 0

# ------------------------------------------------------------------------------ prepare
[ "$(id -u)" = 0 ] || [ -n "${OSXLOQ_NOOWN:-}" ] || die "run as root (recovery's Terminal is root; on a running Mac use sudo)"
say "osxLOQ post-install $(cat "$HERE/VERSION" 2>/dev/null)"
[ "$BUNDLE_OK" = yes ] || die "the osxLOQ folder on the stick is incomplete: $BUNDLE_OK"

if [ -z "$TARGET" ]; then
    ready=()
    for t in ${targets[@]+"${targets[@]}"}; do case "$t" in *"|ready") ready+=("$t") ;; esac; done
    [ ${#ready[@]} = 1 ] || {
        say "Installed macOS volumes found:"; for t in ${targets[@]+"${targets[@]}"}; do say "  $t"; done
        die "$([ ${#ready[@]} = 0 ] && echo "no finished Tahoe install found" || echo "more than one; choose with --target")"; }
    TARGET=${ready[0]%%|*}
fi
line=""; for t in ${targets[@]+"${targets[@]}"}; do [ "${t%%|*}" = "$TARGET" ] && line=$t; done
[ -n "$line" ] || die "$TARGET is not an installed macOS volume"
IFS='|' read -r _ VER BUILD DATA STATE <<< "$line"
[ "$STATE" = ready ] || die "$TARGET: $STATE"

want_wifi=""
case "$WIFI" in
    yes) [ -n "$ESP" ] || die "--wifi yes: no internal OpenCore found"; want_wifi=1 ;;
    auto) [ -n "$card" ] && [ -n "$ESP" ] && [ "$WIFISTATE" != ready ] && want_wifi=1 ;;
esac

step "Plan"
say "  macOS $VER ($BUILD) on $TARGET, Data volume $DATA"
[ $GPU = yes ] && say "  GPU drivers: staged for the first boot (install-combined.sh, then one automatic restart)" \
               || say "  GPU drivers: not staged (--gpu no)"
if [ -n "$want_wifi" ]; then say "  Realtek Wi-Fi ($card): AirPort_RTW89 into the internal OpenCore at $ESP ($ESPDEV)"
elif [ -n "$card" ] && [ "$WIFISTATE" = ready ]; then say "  Realtek Wi-Fi ($card): already set up in the internal OpenCore"
elif [ -n "$card" ]; then say "  Realtek Wi-Fi ($card): not changed ($([ -z "$ESP" ] && echo "no internal OpenCore found" || echo "--wifi $WIFI"))"
else say "  Wi-Fi: no rtw89 card in this laptop, nothing to do"; fi
[ -n "$ESP" ] && [ "$PHX" != enabled ] && say "  ! internal OpenCore: PhxBringup.kext is $PHX. The first-boot install waits for a boot with it enabled."
[ -z "$ESP" ] && say "  ! no internal OpenCore found: the first boot must go through an OpenCore with PhxBringup enabled"
if [ -z "$YES" ]; then
    printf '\nContinue? [y/N] '; read -r a; case "$a" in [Yy]*) ;; *) die "nothing changed" ;; esac
fi

# --- 1. GPU drivers, for the first boot
if [ $GPU = yes ]; then
    step "GPU drivers -> $DATA/Library/osxLOQ"
    [ -n "${OSXLOQ_NOOWN:-}" ] || diskutil enableOwnership "$DATA" >/dev/null 2>&1 || true   # launchd wants root-owned plists
    D="$DATA/Library/osxLOQ"
    rm -rf "$D.new"; mkdir -p "$D.new" || die "cannot write to $DATA"
    tar -xzf "$HERE/payload.tar.gz" -C "$D.new" || die "unpacking the driver payload failed"
    [ -f "$D.new/payload/install-combined.sh" ] || die "payload.tar.gz has no payload/install-combined.sh"
    (cd "$D.new/payload" && shasum -a 256 -c MANIFEST.sha256 --quiet) || die "the driver payload does not match its MANIFEST"
    for f in firstboot.sh report.sh; do cp "$HERE/firstboot/$f" "$D.new/$f"; chmod 755 "$D.new/$f"; done
    cp "$HERE/VERSION" "$D.new/VERSION" 2>/dev/null || true
    printf 'armed\n' > "$D.new/state"
    printf 'prepared %s from %s for macOS %s (%s)\n' "$(date)" "$HERE" "$VER" "$BUILD" > "$D.new/prepared"
    rm -rf "$D"; mv "$D.new" "$D"
    mkdir -p "$DATA/Library/LaunchDaemons" "$DATA/Library/LaunchAgents"
    cp "$HERE/firstboot/com.osxloq.firstboot.plist" "$DATA/Library/LaunchDaemons/com.osxloq.firstboot.plist"
    cp "$HERE/firstboot/com.osxloq.report.plist" "$DATA/Library/LaunchAgents/com.osxloq.report.plist"
    chmod 644 "$DATA/Library/LaunchDaemons/com.osxloq.firstboot.plist" "$DATA/Library/LaunchAgents/com.osxloq.report.plist"
    chmod -R go-w "$D"
    if [ -z "${OSXLOQ_NOOWN:-}" ]; then
        chown -R 0:0 "$D" "$DATA/Library/LaunchDaemons/com.osxloq.firstboot.plist" "$DATA/Library/LaunchAgents/com.osxloq.report.plist" \
            || die "could not make the files root-owned (launchd ignores a daemon that is not)"
    fi
    plutil -lint "$DATA/Library/LaunchDaemons/com.osxloq.firstboot.plist" >/dev/null || die "first-boot daemon plist does not lint"
    say "  ✓ driver payload ($(du -sh "$D/payload" | cut -f1)) and first-boot service in place"
fi

# --- 2. Realtek Wi-Fi in the internal OpenCore
if [ -n "$want_wifi" ]; then
    step "Realtek Wi-Fi -> $ESP/EFI/OC"
    K="$ESP/EFI/OC/Kexts"
    W=$(mktemp -d /tmp/osxloq-wifi.XXXXXX)
    tar -xzf "$HERE/wifi-kexts.tar.gz" -C "$W" || die "unpacking the Wi-Fi kexts failed"
    for k in $WIFI_KEXTS; do [ -f "$W/kexts/$k/Contents/Info.plist" ] || die "wifi-kexts.tar.gz lacks $k"; done
    for k in $WIFI_KEXTS; do
        if [ "$k" = AMFIPass.kext ] && [ -d "$K/AMFIPass.kext" ]; then continue; fi   # nullarc's own copy stays
        rm -rf "$K/$k"
        ditto --norsrc --noextattr --noacl "$W/kexts/$k" "$K/$k" || die "copying $k to the EFI failed"
    done
    find "$K" -name '._*' -delete 2>/dev/null
    BK="$CFG.osxloq-$(date +%Y%m%d-%H%M%S)"
    cp "$CFG" "$BK" || die "could not back up config.plist"
    "$HELPER" --wifi-config install "$CFG" || { cp "$BK" "$CFG"; die "config.plist edit failed; the original is restored"; }
    plutil -lint "$CFG" >/dev/null || { cp "$BK" "$CFG"; die "edited config.plist does not lint; the original is restored"; }
    rm -rf "$W"
    say "  ✓ AirPort_RTW89 0.7.1 set up in the internal OpenCore (backup: $(basename "$BK"))"
fi

step "Done"
say "Restart now and boot Macintosh HD through your INTERNAL OpenCore (not this stick: its OpenCore keeps PhxBringup off)."
[ $GPU = yes ] && say "The first boot installs the GPU drivers before the login window and restarts once by itself, within a few
minutes. Wait for that restart before you go through Setup Assistant. Log: /var/log/osxloq-firstboot.log"
exit 0
