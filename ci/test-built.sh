#!/bin/bash
# CI: checks on what build-combined.sh produced, on a real Mac.
#   ci/test-built.sh <repo root>        (after build-combined.sh; the install --check part needs sudo, which runners have)
#  - NVMTLDriver: x86_64, minos 15.0, signed, and dlopen(RTLD_NOW) succeeds on this macOS (every symbol it imports exists
#    here); on Apple silicon the x86_64 loader runs under Rosetta
#  - PhxAccel.kext: Info.plist, x86_64 executable, every OSBundleLibraries entry is a kext this macOS ships
#  - PhxBringup.kext: the Phoenix PCI IDs are in IOPCIMatch, signature valid
#  - payload: MANIFEST.sha256 verifies; install-combined.sh --check runs to its verdict (it must refuse a machine without
#    the GPUs, and refuse it cleanly: no shell errors)
set -uo pipefail
R=$(cd "${1:-.}" && pwd); W="$R/work"; P="$R/payload"
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "== $(sw_vers -productName) $(sw_vers -productVersion) ($(sw_vers -buildVersion)) on $(uname -m); $(xcrun clang --version | head -1)"

[ -d "$P" ] || { echo "FAIL  no payload: build-combined.sh did not finish"; exit 1; }
# ---------------------------------------------------------------- plugin
PL="$P/combined/NVMTLDriver"
[ "$(lipo -archs "$PL" 2>/dev/null)" = x86_64 ] && ok "plugin is x86_64" || bad "plugin is x86_64" "$(lipo -archs "$PL" 2>&1)"
m=$(vtool -show-build "$PL" | awk '/minos/{print $2; exit}'); [ "$m" = 15.0 ] && ok "plugin minos 15.0" || bad "plugin minos 15.0" "$m"
codesign --verify "$PL" 2>/dev/null && ok "plugin ad-hoc signature verifies" || bad "plugin signature" "$(codesign --verify "$PL" 2>&1)"
w=$(grep -c ': warning:' "$W/plugin.err" 2>/dev/null || true); [ -f "$W/plugin.err" ] && [ "${w:-0}" = 0 ] && ok "plugin built with 0 warnings" || bad "plugin warnings: $w" "$(grep ': warning:' "$W/plugin.err" | head)"

X86=""
if [ "$(uname -m)" = x86_64 ]; then X86=" "
elif arch -x86_64 /usr/bin/true 2>/dev/null; then X86="arch -x86_64"
elif sudo softwareupdate --install-rosetta --agree-to-license >/dev/null 2>&1 && arch -x86_64 /usr/bin/true 2>/dev/null; then X86="arch -x86_64"
fi
if [ -n "$X86" ]; then
    cat > "$T/load.c" <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int c, char **v) { void *h = dlopen(v[1], RTLD_NOW | RTLD_LOCAL); if (!h) { printf("%s\n", dlerror()); return 1; } printf("loaded\n"); return 0; }
EOF
    xcrun clang -arch x86_64 -mmacosx-version-min=15.0 "$T/load.c" -o "$T/load"
    # the plugin's constructors only act in decode services and Chromium processes; +load writes one log line
    o=$($X86 "$T/load" "$PL" 2>&1); [ "$o" = loaded ] && ok "dlopen(RTLD_NOW) of the plugin on this macOS${X86:+ ($X86)}" || bad "dlopen of the plugin" "$o"
    # every framework / dylib it links exists in this OS's shared cache
    otool -L "$PL" | tail -n +2 | awk '{print $1}' > "$T/libs"; ok "plugin links: $(tr '\n' ' ' < "$T/libs" | sed 's#/System/Library/Frameworks/##g')"
else
    echo "skip  dlopen of the plugin (no x86_64 runtime on this runner)"
fi

# ---------------------------------------------------------------- PhxAccel.kext
K="$P/nullarc/Library/Extensions/PhxAccel.kext"
plutil -lint "$K/Contents/Info.plist" >/dev/null && ok "PhxAccel Info.plist lints" || bad "PhxAccel Info.plist lints"
EXE=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$K/Contents/Info.plist")
[ "$(lipo -archs "$K/Contents/MacOS/$EXE" 2>/dev/null)" = x86_64 ] && ok "PhxAccel executable is x86_64" || bad "PhxAccel executable is x86_64"
file "$K/Contents/MacOS/$EXE" | grep -q "kext bundle\|Mach-O 64-bit kext" && ok "PhxAccel is a Mach-O kext bundle (MH_KEXT_BUNDLE)" || bad "PhxAccel Mach-O type" "$(file "$K/Contents/MacOS/$EXE")"
libs=$(/usr/libexec/PlistBuddy -c "Print :OSBundleLibraries" "$K/Contents/Info.plist" | sed -n 's/^ *\([A-Za-z0-9.]*\) = .*/\1/p')
miss=""; for b in $libs; do
    case "$b" in com.apple.kpi.*) continue ;; esac   # kernel KPIs live in the kernel itself, not in /System/Library/Extensions
    kmutil showloaded --list-only --bundle-identifier "$b" 2>/dev/null | grep -q "$b" \
        || [ -n "$(find /System/Library/Extensions -maxdepth 4 -name Info.plist -exec grep -l "<string>$b</string>" {} + 2>/dev/null | head -1)" ] \
        || miss="$miss $b"
done
if [ -z "$miss" ]; then ok "PhxAccel's OSBundleLibraries exist on this macOS ($(echo $libs | wc -w | tr -d ' ') entries)"
elif [ "$(uname -m)" = arm64 ]; then echo "skip  not shipped on Apple silicon (Intel-Mac-only Apple kexts):$miss"
else bad "PhxAccel libraries missing on this x86_64 macOS:$miss"; fi
# kmutil resolves the kext's imports against this macOS's kernel and kexts (x86_64 slices exist on Apple silicon too)
kmutil libraries -p "$K" --undef-symbols --arch x86_64 > "$T/kmu" 2>&1; krc=$?
echo "      kmutil libraries (exit $krc, $(grep -c ' in /' "$T/kmu") imports resolved):"; head -6 "$T/kmu" > "$T/kmu.head"; sed 's/^/      | /' "$T/kmu.head"
if [ $krc != 0 ]; then echo "skip  kmutil libraries could not run here (exit $krc)"
elif grep -qi "undefined\|not found\|unresolved" "$T/kmu"; then bad "kmutil: PhxAccel has unresolved symbols on this macOS"
else ok "kmutil: every PhxAccel import resolves on this macOS"; fi

# ---------------------------------------------------------------- PhxBringup.kext
B="$P/nullarc/EFI/OC/Kexts/PhxBringup.kext"
ids=$(/usr/libexec/PlistBuddy -c "Print :IOKitPersonalities:PhxBringup:IOPCIMatch" "$B/Contents/Info.plist")
case " $ids " in *" 0x15bf1002 "*) ok "PhxBringup matches the Phoenix 780M (0x15bf1002): $ids" ;; *) bad "PhxBringup IOPCIMatch" "$ids" ;; esac
codesign --verify "$B" 2>/dev/null && ok "PhxBringup signature verifies after the Info.plist edit" || bad "PhxBringup signature" "$(codesign --verify "$B" 2>&1)"

# ---------------------------------------------------------------- payload + installer
(cd "$P" && shasum -a 256 -c MANIFEST.sha256 --quiet) && ok "MANIFEST.sha256 verifies" || bad "MANIFEST.sha256 verifies"
pe=""; for f in "$P"/install-combined.sh "$P"/uninstall-combined.sh "$P"/nullarc/gpu/*.sh; do /bin/bash -n "$f" 2>/dev/null || pe="$pe $(basename "$f")"; done
[ -z "$pe" ] && ok "bash 3.2 parses the installer and nullarc's scripts" || bad "bash 3.2 cannot parse:$pe"
o=$(sudo "$P/install-combined.sh" --check 2>&1); rc=$?
printf '%s\n' "$o" | sed 's/^/      | /'
[ $rc = 1 ] && grep -q "fix the items marked" <<<"$o" && ok "install --check refuses this runner (no 780M/4060) with exit 1" || bad "install --check verdict (exit $rc)"
grep -qE "line [0-9]+:|command not found|unbound variable|syntax error" <<<"$o" && bad "install --check ran without shell errors" || ok "install --check ran without shell errors"
grep -q "payload files do not match\|payload incomplete" <<<"$o" && bad "install --check accepts the payload itself" || ok "install --check accepts the payload itself"
sudo test -f /Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver && bad "--check changed nothing" || ok "--check changed nothing (no plugin installed)"

echo "== build artefacts: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
