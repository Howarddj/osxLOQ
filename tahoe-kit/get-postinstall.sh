#!/bin/bash
# Download the osxLOQ post-install bundle (osxLOQ-postinstall.tar.gz) built by the newest successful
# "macOS build + tests" run on main of github.com/Howarddj/osxLOQ, with the GitHub CLI.
#
#   ./get-postinstall.sh [DIR]          -> DIR/osxLOQ-postinstall.tar.gz (default: ~/Downloads); prints its path last
#
# The repository is private, so gh must be logged in (gh auth login). Without gh: open the repository's Actions tab,
# the newest green "macOS build + tests" run, and download the artifact osxLOQ-postinstall-<commit>; unzip it.
set -euo pipefail
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH     # see make-tahoe-usb.sh
REPO=${OSXLOQ_REPO:-Howarddj/osxLOQ}
OUT=${1:-$HOME/Downloads}
die() { echo "✗ $*" >&2; exit 1; }
command -v gh >/dev/null || die "the GitHub CLI is not installed (https://cli.github.com; Arch: github-cli, Debian/Ubuntu/Fedora: gh)"
gh auth status >/dev/null 2>&1 || die "gh is not logged in: run  gh auth login"
read -r id sha < <(gh run list -R "$REPO" -w "macOS build + tests" -b main -s success -L 1 --json databaseId,headSha \
                     -q '.[0] | "\(.databaseId) \(.headSha)"') || true
[ -n "${id:-}" ] || die "no successful 'macOS build + tests' run on main of $REPO"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "== run $id (commit ${sha:0:7}): artifact osxLOQ-postinstall-$sha" >&2
gh run download "$id" -R "$REPO" -n "osxLOQ-postinstall-$sha" -D "$T" >&2 || die "download failed (artifacts are kept 30 days: re-run the workflow if it expired)"
f=$(find "$T" -name osxLOQ-postinstall.tar.gz | head -1); [ -n "$f" ] || die "the artifact has no osxLOQ-postinstall.tar.gz"
tar -tzf "$f" | grep -qx osxLOQ/postinstall.sh || die "the downloaded bundle is incomplete"
mkdir -p "$OUT"; cp "$f" "$OUT/osxLOQ-postinstall.tar.gz"
echo "✓ osxLOQ post-install from commit ${sha:0:7}" >&2
echo "$OUT/osxLOQ-postinstall.tar.gz"
