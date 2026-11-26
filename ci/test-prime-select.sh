#!/bin/bash
# CI: prime-select and prime-run on real macOS — /bin/bash 3.2, Apple's PlistBuddy, plutil, launchctl — against a scratch
# OpenCore config.plist. Only ioreg is faked (a runner has no GPUs). Run as root (sudo) after build-combined.sh, so
# work/nullmoth/plugin/nvmtl_card_select.h exists for the NVMTL_CARD parse check.
#   sudo ci/test-prime-select.sh <repo root>
set -uo pipefail
R=$(cd "${1:-.}" && pwd)
PS="$R/prime-select/prime-select"; PR="$R/prime-select/prime-run"
PB=/usr/libexec/PlistBuddy
GUID=7C436110-AB2A-4BBB-A880-FE41995C9F82
T=$(mktemp -d /tmp/prime-select-test.XXXXXX); chmod 755 "$T"; trap 'rm -rf "$T"' EXIT
export PRIME_GPU_DIR="$T/gpu" PRIME_GPUBUNDLES="$T/GPUBundles" PRIME_CONFDIR="$T/conf"
mkdir -p "$T/EFI/OC" "$T/bin" "$PRIME_GPUBUNDLES/nvmtl"
CFG="$T/EFI/OC/config.plist"
FAILS=0; N=0
ok()   { N=$((N+1)); printf 'ok    %s\n' "$1"; }
bad()  { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; return 0; }
check(){ local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
args() { "$PB" -c "Print :NVRAM:Add:$GUID:boot-args" "$CFG"; }
has()  { case " $(args) " in *" $1 "*) return 0 ;; esac; return 1; }
count(){ local n=0 t; for t in $(args); do [ "$t" = "$1" ] && n=$((n+1)); done; echo $n; }
phx()  { "$PB" -c "Print :Kernel:Add:1:Enabled" "$CFG"; }
required_all() { local a; for a in amfi=0x80 amfi_get_out_of_my_way=0x1 ipc_control_port_options=0 -amfipassbeta phxdebug=1 nvfb=1 nvaccel=1 nvfbheads=4 -nvkmsnosmooth; do has "$a" || { echo "missing $a"; return 1; }; done; }

# a trimmed OpenCore config: boot-args deleted by OpenCore each boot (as in the opencore-7840hs-kit), PhxBringup second in Kernel -> Add
cat > "$CFG" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Kernel</key><dict><key>Add</key><array>
 <dict><key>BundlePath</key><string>Lilu.kext</string><key>Enabled</key><true/></dict>
 <dict><key>BundlePath</key><string>PhxBringup.kext</string><key>Enabled</key><true/></dict>
</array></dict>
<key>NVRAM</key><dict>
 <key>Add</key><dict><key>$GUID</key><dict>
  <key>boot-args</key><string>-v keepalc=1 amfi=0x80 -nvoff</string>
  <key>csr-active-config</key><data>AAAAAA==</data>
 </dict></dict>
 <key>Delete</key><dict><key>$GUID</key><array><string>boot-args</string><string>csr-active-config</string></array></dict>
</dict>
</dict></plist>
EOF
plutil -lint "$CFG" >/dev/null || { echo "fixture does not parse"; exit 1; }

say_bash() { /bin/bash -c 'echo "$BASH_VERSION"'; }
echo "== /bin/bash $(say_bash), $(sw_vers -productName) $(sw_vers -productVersion) $(uname -m)"

# ---------------------------------------------------------------- modes
run_mode() { "$PS" --efi "$T/EFI" "$1" > "$T/out.$1" 2>&1; }

check "dry run changes nothing" bash -c "cp '$CFG' '$T/before'; '$PS' --dry-run --efi '$T/EFI' nvidia >/dev/null && cmp -s '$CFG' '$T/before'"

run_mode on-demand || bad "on-demand exits 0" "$(cat "$T/out.on-demand")"
has nvmultigpu=1 && ! has -nvoff && ok "on-demand: nvmultigpu=1 set, -nvoff removed" || bad "on-demand: nvmultigpu=1 set, -nvoff removed" "$(args)"
has -v && has keepalc=1 && ok "unrelated boot-args (-v keepalc=1) kept" || bad "unrelated boot-args kept" "$(args)"
m=$(required_all) && ok "every REQUIRED boot-arg present" || bad "every REQUIRED boot-arg present" "$m"
[ "$(count amfi=0x80)" = 1 ] && ok "amfi=0x80 not duplicated" || bad "amfi=0x80 not duplicated" "$(args)"
! has nvrtd3=1 && ok "no nvrtd3 without NVRTD3RES" || bad "no nvrtd3 without NVRTD3RES" "$(args)"
[ "$(phx)" = true ] && ok "on-demand: PhxBringup enabled" || bad "on-demand: PhxBringup enabled" "$(phx)"
csr=$("$PB" -x -c "Print :NVRAM:Add:$GUID:csr-active-config" "$CFG" | tr -d ' \t\n')
case "$csr" in *'<data>fwoAAA==</data>'*) ok "csr-active-config = 7F0A0000 (bash 3.2 printf of \\x00 bytes)" ;; *) bad "csr-active-config = 7F0A0000" "$csr" ;; esac
plutil -lint "$CFG" >/dev/null && ok "config.plist still lints" || bad "config.plist still lints"
ls "$CFG".prime-select.* >/dev/null 2>&1 && ok "a backup was written next to config.plist" || bad "a backup was written next to config.plist"
[ -e "$PRIME_GPU_DIR/phxboot-combined" ] && [ -e "$PRIME_GPU_DIR/phxboot-m2" ] && [ ! -e "$PRIME_GPU_DIR/phxboot-off" ] \
    && ok "nullarc flags: combined + m2, not off" || bad "nullarc flags: combined + m2, not off" "$(ls "$PRIME_GPU_DIR")"
[ "$(cat "$PRIME_CONFDIR/mode")" = on-demand ] && ok "mode file says on-demand" || bad "mode file says on-demand"

mkdir -p "$PRIME_CONFDIR"; echo 'NVRTD3RES=_SB.PCI0.GPP0.PEGP' > "$PRIME_CONFDIR/prime.conf"
run_mode on-demand || bad "on-demand (with NVRTD3RES) exits 0" "$(cat "$T/out.on-demand")"
has nvrtd3=1 && has nvrtd3res=_SB.PCI0.GPP0.PEGP && [ "$(count nvmultigpu=1)" = 1 ] \
    && ok "on-demand with NVRTD3RES adds nvrtd3=1 nvrtd3res=…, no duplicates" || bad "on-demand with NVRTD3RES" "$(args)"

sleep 1   # backups are named by the second
run_mode nvidia || bad "nvidia exits 0" "$(cat "$T/out.nvidia")"
has -phxbringupoff && ! has nvmultigpu=1 && ! has nvrtd3=1 && ! has nvrtd3res=_SB.PCI0.GPP0.PEGP \
    && ok "nvidia: -phxbringupoff, on-demand's args removed" || bad "nvidia: -phxbringupoff, on-demand's args removed" "$(args)"
[ "$(phx)" = false ] && ok "nvidia: PhxBringup disabled" || bad "nvidia: PhxBringup disabled" "$(phx)"
[ -e "$PRIME_GPU_DIR/phxboot-off" ] && ok "nvidia: phxboot-off set" || bad "nvidia: phxboot-off set"

run_mode nvidia-copy || bad "nvidia-copy exits 0" "$(cat "$T/out.nvidia-copy")"
has nmhybrid=1 && [ "$(count -phxbringupoff)" = 1 ] && ok "nvidia-copy: nmhybrid=1, -phxbringupoff once" || bad "nvidia-copy" "$(args)"
grep -q "NMGopFB.kext is not installed" "$T/out.nvidia-copy" && ok "nvidia-copy warns that NMGopFB is missing" || bad "nvidia-copy warns that NMGopFB is missing"

run_mode igpu || bad "igpu exits 0" "$(cat "$T/out.igpu")"
has -nvoff && ! has nmhybrid=1 && ! has -phxbringupoff && [ "$(count -nvoff)" = 1 ] \
    && ok "igpu after nvidia-copy: -nvoff once, nothing left over" || bad "igpu after nvidia-copy" "$(args)"
[ "$(phx)" = true ] && [ ! -e "$PRIME_GPU_DIR/phxboot-off" ] && ok "igpu: PhxBringup back on, phxboot-off removed" || bad "igpu: PhxBringup back on"
m=$(required_all) && ok "REQUIRED boot-args survive four switches" || bad "REQUIRED boot-args survive four switches" "$m"

"$PS" --efi "$T/EFI" bogus >/dev/null 2>&1 && bad "an unknown mode is refused" || ok "an unknown mode is refused"

# ---------------------------------------------------------------- query reads the mode back
for m in on-demand nvidia nvidia-copy igpu; do
    run_mode "$m" >/dev/null 2>&1
    q=$("$PS" --efi "$T/EFI" query 2>&1)
    grep -q "^configured (next boot): $m\$" <<<"$q" && ok "query reads back $m" || bad "query reads back $m" "$(head -3 <<<"$q")"
done
grep -q "boot-args deleted by OpenCore each boot: yes" <<<"$q" && ok "query sees NVRAM -> Delete boot-args" || bad "query sees NVRAM -> Delete boot-args"

# ---------------------------------------------------------------- per-app list
"$PS" app Blender nvidia >/dev/null && "$PS" app "Blender Helper" igpu >/dev/null && "$PS" app Game nvidia >/dev/null \
    && ok "app: three entries added" || bad "app: three entries added" "$(cat "$PRIME_CONFDIR/apps.conf")"
"$PS" app Blender default >/dev/null
L=$(grep -vE '^\s*(#|$)' "$PRIME_CONFDIR/apps.conf")
[ "$L" = "$(printf 'igpu Blender Helper\nnvidia Game')" ] && ok "app … default removes Blender only, not 'Blender Helper'" || bad "app default" "$L"
"$PS" app Game igpu >/dev/null; [ "$(grep -c ' Game$' "$PRIME_CONFDIR/apps.conf")" = 1 ] && grep -q '^igpu Game$' "$PRIME_CONFDIR/apps.conf" \
    && ok "app: reassigning replaces the line" || bad "app: reassigning replaces the line" "$(cat "$PRIME_CONFDIR/apps.conf")"
"$PS" app "a,b" nvidia >/dev/null 2>&1 && bad "a name with a comma is refused" || ok "a name with a comma is refused"
"$PS" app Blender nvidia >/dev/null

# ---------------------------------------------------------------- live GPUs (fake ioreg) -> NVMTL_CARD
cat > "$T/bin/ioreg" <<'EOF'
#!/bin/bash
# fake: the 780M's NMXAccel registered before the 4060's NVAccel (lower registry id), as phxboot loads PhxAccel first
case "$*" in
  *"-c NVAccel"*)  echo '+-o NVAccel  <class NVAccel, id 0x1000007b2, registered, matched, active, busy 0 (0 ms), retain 9>' ;;
  *"-c NMXAccel"*) echo '+-o NMXAccel  <class NMXAccel, id 0x100000561, registered, matched, active, busy 0 (0 ms), retain 9>' ;;
esac
EOF
chmod 755 "$T/bin/ioreg"
export PATH="$T/bin:$PATH"
q=$("$PS" --efi "$T/EFI" query 2>&1)
grep -q "card 0: NMXAccel" <<<"$q" && grep -q "card 1: NVAccel" <<<"$q" && ok "query orders cards by registry id" || bad "query orders cards" "$q"
o=$("$PS" --dry-run apply-apps 2>&1)
want='Blender Helper=0,Game=0,Blender=1,*=0'
grep -qF "NVMTL_CARD $want" <<<"$o" && ok "apply-apps builds $want" || bad "apply-apps builds the spec" "$o"

# the same string through NullMoth's own parser (the patched header from build-combined.sh)
H="$R/work/nullmoth/plugin"
if [ -f "$H/nvmtl_card_select.h" ]; then
    cat > "$T/parse.c" <<'EOF'
#include <stdio.h>
#include <string.h>
#include "nvmtl_card_select.h"
int main(int c, char **v) { for (int i = 2; i < c; i++) printf("%s=%d\n", v[i], nvmtl_card_for(v[1], v[i])); return 0; }
EOF
    cc -I "$H" "$T/parse.c" -o "$T/parse" && p=$("$T/parse" "$want" "Blender" "Blender Helper" "Game" "Finder" "BlenderX")
    [ "$p" = "$(printf 'Blender=1\nBlender Helper=0\nGame=0\nFinder=0\nBlenderX=0')" ] \
        && ok "NullMoth's nvmtl_card_for parses it as intended (spaces, * default, no prefix match)" || bad "nvmtl_card_for parse" "$p"
else
    bad "patched nvmtl_card_select.h present (run build-combined.sh first)"
fi

# real launchctl, as the logged-in user would (the LaunchAgent runs apply-apps unprivileged)
U=${SUDO_USER:-}
if [ -n "$U" ]; then
    cp "$PS" "$T/ps"; chmod 755 "$T/ps"; chown -R "$U" "$T"
    sudo -u "$U" env PATH="$PATH" PRIME_CONFDIR="$PRIME_CONFDIR" "$T/ps" apply-apps > "$T/apply.out" 2>&1
    g=$(sudo -u "$U" launchctl getenv NVMTL_CARD 2>/dev/null)
    [ "$g" = "$want" ] && ok "launchctl setenv/getenv round trip as $U" || bad "launchctl setenv/getenv round trip" "got '$g'; $(cat "$T/apply.out")"
    sudo -u "$U" launchctl unsetenv NVMTL_CARD 2>/dev/null || true
else
    echo "skip  launchctl round trip (not run through sudo)"
fi

# prime-run picks the live ordinal
e=$("$PR" /usr/bin/env 2>&1 | grep '^NVMTL_CARD=')
[ "$e" = NVMTL_CARD=1 ] && ok "prime-run puts the 4060 (card 1) in the environment" || bad "prime-run → NVMTL_CARD=1" "$e"
e=$(PRIME_GPU=igpu "$PR" /usr/bin/env 2>&1 | grep '^NVMTL_CARD=')
[ "$e" = NVMTL_CARD=0 ] && ok "PRIME_GPU=igpu prime-run → card 0" || bad "PRIME_GPU=igpu prime-run → card 0" "$e"
plutil -lint "$R/prime-select/local.prime-select.apply-apps.plist" >/dev/null && ok "login agent plist lints" || bad "login agent plist lints"

# no NVIDIA → apply-apps must not set a half spec
printf '#!/bin/bash\ncase "$*" in *NMXAccel*) echo "+-o NMXAccel  <class NMXAccel, id 0x100000561, registered>";; esac\n' > "$T/bin/ioreg"
o=$("$PS" --dry-run apply-apps 2>&1)
grep -q "NVMTL_CARD left unset" <<<"$o" && ok "apply-apps with one GPU leaves NVMTL_CARD unset" || bad "apply-apps with one GPU" "$o"
"$PR" /usr/bin/true >/dev/null 2>&1 && bad "prime-run without an NVIDIA accelerator fails" || ok "prime-run without an NVIDIA accelerator fails"

echo "== prime-select: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
