#!/bin/bash
# CI: the Partition Manager the OpenCore kit installs (github.com/Howarddj/opencore-partmgr, pinned by
# opencore-kit/partmgr/fetch-partmgr.sh). Fetches it (SHA-256 checked), runs that repo's QEMU/OVMF + OpenCore test
# suite (pinned commit) against the fetched binary, and checks the kit's Misc -> Tools entry with ocvalidate.
#   sudo -E ci/test-partmgr.sh <repo root>
set -uo pipefail
R=$(cd "${1:-.}" && pwd); K="$R/opencore-kit"; F=0
ok() { echo "ok    $1"; }; bad() { echo "FAIL  $1"; [ -n "${2:-}" ] && echo "$2" | sed 's/^/      /'; F=1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq qemu-system-x86 ovmf mtools gdisk dosfstools e2fsprogs \
    ntfs-3g btrfs-progs fdisk git python3-pexpect python3-pip >/dev/null || { echo "FAIL  installing packages"; exit 1; }
python3 -c 'import pyte' 2>/dev/null || pip3 install -q --break-system-packages pyte >/dev/null || { echo "FAIL  pyte"; exit 1; }
[ -e /dev/kvm ] && chmod 666 /dev/kvm 2>/dev/null
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
V=$(sed -n 's/^VERSION=//p' "$K/partmgr/fetch-partmgr.sh")
o=$(bash "$K/partmgr/fetch-partmgr.sh" 2>&1) && [ -s "$K/partmgr/PartMgr.efi" ] && ok "fetch-partmgr.sh: PartMgr.efi $V, SHA-256 checked" \
    || { bad "fetch-partmgr.sh" "$o"; exit 1; }
OCZ=${OC_CACHE:-$T}/OpenCore-1.0.8-RELEASE.zip
[ -f "$OCZ" ] || curl -fsSL --retry 3 -o "$OCZ" https://github.com/acidanthera/OpenCorePkg/releases/download/1.0.8/OpenCore-1.0.8-RELEASE.zip

# the kit's Tools entry, on OpenCore's Sample.plist, through ocvalidate (and idempotent)
mkdir -p "$T/EFI/OC/Tools"; cp "$K/partmgr/PartMgr.efi" "$T/EFI/OC/Tools/"
unzip -p "$OCZ" Docs/Sample.plist > "$T/EFI/OC/config.plist"; unzip -p "$OCZ" Utilities/ocvalidate/ocvalidate.linux > "$T/ocv"; chmod +x "$T/ocv"
o=$(cd "$K" && python3 - "$T/EFI" <<'P'
import plistlib, sys, update_config as u
p = sys.argv[1] + "/OC/config.plist"; c = plistlib.load(open(p, "rb")); log = []
u.partmgr_entry(c, sys.argv[1] + "/OC", log); u.partmgr_entry(c, sys.argv[1] + "/OC", log)
plistlib.dump(c, open(p, "wb")); t = [e for e in c["Misc"]["Tools"] if e["Path"] == "PartMgr.efi"]
print(len(t), t[0]["RealPath"], t[0]["TextMode"], t[0]["Enabled"], len(log))
P
)
[ "$o" = "1 True True True 1" ] && ok "update_config.py adds one Tools entry (RealPath, TextMode), a second run changes nothing" || bad "Tools entry" "$o"
o=$("$T/ocv" "$T/EFI/OC/config.plist" 2>&1); grep -q "No issues found" <<<"$o" && ok "ocvalidate 1.0.8: config with the entry" || bad "ocvalidate" "$o"

# the repo's own test suite on the fetched binary, at a pinned commit (v1.0's tests + running the OpenCore part without KVM,
# which GitHub's runners need; the binary those tests built is byte-identical to the v1.0 release)
TESTS=a8ef3ada033028be73b90ec04001d231064aaa78
if git init -q "$T/src" && git -C "$T/src" fetch -q --depth 1 https://github.com/Howarddj/opencore-partmgr "$TESTS" 2>"$T/git.log" \
        && git -C "$T/src" checkout -q FETCH_HEAD 2>>"$T/git.log"; then
    timeout 1200 python3 "$T/src/test/run-tests.py" "$K/partmgr/PartMgr.efi" "$OCZ" || F=1
else bad "fetching opencore-partmgr's tests ($TESTS)" "$(cat "$T/git.log")"; fi
[ $F = 0 ] && echo "== Partition Manager: all passed" || { echo "== Partition Manager: FAILED"; exit 1; }
