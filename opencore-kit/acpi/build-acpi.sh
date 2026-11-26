#!/bin/bash
# Dump THIS laptop's ACPI tables, generate the SSDTs macOS needs, and compile them — on Arch Linux.
#
#   sudo ./build-acpi.sh            → writes ./out/*.aml (+ .dsl sources and report.txt)
#
# Needs the `acpica` package (iasl); offered via pacman if missing.
# Nothing on the system is changed: the tables are only read from /sys/firmware/acpi/tables.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT="$HERE/out"; DUMP="$HERE/dump"

[ "$(id -u)" = 0 ] || { echo "✗ run with sudo (ACPI tables are root-only)"; exit 1; }
if ! command -v iasl >/dev/null; then
    read -r -p "iasl is missing. Install acpica with pacman? [Y/n] " a
    [[ "$a" =~ ^[Nn] ]] && exit 1
    pacman -S --needed --noconfirm acpica
fi
T=${ACPI_TABLES:-/sys/firmware/acpi/tables}   # override only for testing
[ -r "$T/DSDT" ] || { echo "✗ $T/DSDT not readable — not booted in UEFI/ACPI mode?"; exit 1; }

rm -rf "$DUMP" "$OUT"; mkdir -p "$DUMP" "$OUT"
cp "$T/DSDT" "$DUMP/DSDT.dat"
cp "$T/APIC" "$DUMP/APIC.dat"
for s in "$T"/SSDT*; do cp "$s" "$DUMP/$(basename "$s").dat"; done
echo "== dumped $(ls "$DUMP" | wc -l) tables to $DUMP"

# Disassemble every table. SSDTs are disassembled together with the DSDT (-e) so cross-table
# references resolve; a failure on one SSDT only loses that table's devices.
cd "$DUMP"
iasl -d DSDT.dat >/dev/null 2>&1 || echo "! DSDT disassembly reported errors (continuing)"
iasl -d APIC.dat >/dev/null 2>&1 || echo "! APIC disassembly reported errors"
for s in SSDT*.dat; do
    iasl -e DSDT.dat -d "$s" >/dev/null 2>&1 || iasl -d "$s" >/dev/null 2>&1 || echo "! could not disassemble $s (skipped)"
done

echo "== generating SSDTs"
python3 "$HERE/gen_ssdts.py" "$DUMP" "$OUT"

echo "== compiling"
cd "$OUT"
fail=0
for f in *.dsl; do
    if iasl -vw 3168 "$f" >"${f%.dsl}.log" 2>&1 && [ -s "${f%.dsl}.aml" ]; then
        echo "  ✓ ${f%.dsl}.aml"; rm -f "${f%.dsl}.log"
    else
        echo "  ✗ $f failed — see ${f%.dsl}.log"; fail=1
    fi
done
# Leave the files owned by the user who ran sudo
[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": "$DUMP" "$OUT"
echo
[ $fail = 0 ] && echo "✓ Done. Next: sudo ./install-into-efi.sh --dry-run   (from the kit folder)" || exit 1
