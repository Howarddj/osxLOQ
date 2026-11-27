#!/bin/bash
# CI: smoke-test the three packaged Linux apps from apps/build-apps.sh.
#   ci/test-apps.sh <repo root>       (needs xvfb-run; ImageMagick's import for screenshots, optional)
# For each zip: unpacks, --version, --check-python with a Steam-style LD_LIBRARY_PATH set (the programs the app starts
# must not see its bundled libraries: the pyexpat/XML_GetCurrentByteIndex64 bug), starts the window under Xvfb and
# checks that it stays up, and compares the kit it unpacked into the data folder with the kit in the repo.
set -uo pipefail
R=$(cd "${1:-.}" && pwd); D=$R/apps/dist
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FAILS=0; N=0
ok()  { N=$((N+1)); printf 'ok    %s\n' "$1"; return 0; }
bad() { N=$((N+1)); FAILS=$((FAILS+1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
mkdir -p "$T/shim" "$R/apps/dist/screens"
cat > "$T/shim/python3" <<'EOF'
#!/bin/sh
echo "child LD_LIBRARY_PATH='${LD_LIBRARY_PATH:-}'" >&2
exec /usr/bin/python3 "$@"
EOF
chmod 755 "$T/shim/python3"

# name  version  kit-in-repo  data-subdir
while read -r name ver kit sub; do
    echo "== $name"
    [ -f "$D/$name.zip" ] || { bad "$name.zip exists"; continue; }
    (cd "$T" && unzip -qo "$D/$name.zip") || { bad "$name.zip unpacks"; continue; }
    B="$T/$name/$name"
    for f in "$name" install.sh icon.png README.md "$name.desktop"; do [ -e "$T/$name/$f" ] || bad "$name.zip has $f"; done
    v=$("$B" --version 2>&1 | head -1 | tr ' ' -); [ "$v" = "$ver" ] && ok "$name --version: $v" || bad "$name --version" "got '$v', want '$ver'"
    o=$(PATH="$T/shim:$PATH" LD_LIBRARY_PATH=/opt/steam/runtime/lib "$B" --check-python 2>&1); rc=$?
    { [ $rc = 0 ] && grep -q "python3 OK" <<<"$o" && grep -q "child LD_LIBRARY_PATH=''" <<<"$o"; } \
        && ok "$name: system python3 reads plists, sees no bundled LD_LIBRARY_PATH" || bad "$name --check-python (exit $rc)" "$o"
    X="$T/data-$name"
    XDG_DATA_HOME="$X" xvfb-run -a -s "-screen 0 1280x860x24" bash -c "
        '$B' > '$T/$name.log' 2>&1 & P=\$!
        sleep 8
        command -v import >/dev/null && import -window root '$R/apps/dist/screens/$name.png' 2>/dev/null
        kill -0 \$P 2>/dev/null && echo alive > '$T/$name.alive'
        kill \$P 2>/dev/null; wait \$P 2>/dev/null; true"
    [ -f "$T/$name.alive" ] && ok "$name: window up for 8 s under Xvfb" || bad "$name: window up for 8 s" "$(tail -15 "$T/$name.log")"
    k=$(ls -d "$X/$sub"/* 2>/dev/null | head -1)
    if [ -n "$k" ] && diff -rq -x __pycache__ "$R/$kit" "$k" > "$T/kd" 2>&1; then ok "$name: unpacked kit = $kit"
    else bad "$name: unpacked kit = $kit" "${k:-no kit folder in $X/$sub}; $(head -5 "$T/kd" 2>/dev/null)"; fi
done <<EOF
oc7840hs-setup 1.2.0 opencore-kit opencore-7840hs
tahoe-usb-builder-arch 1.1.0-arch apps/tahoe-usb-builder/kit-arch tahoe-usb-builder
tahoe-usb-builder 1.1.0-generic apps/tahoe-usb-builder/kit-generic tahoe-usb-builder
EOF
echo "== apps: $((N-FAILS))/$N passed"
[ $FAILS = 0 ]
