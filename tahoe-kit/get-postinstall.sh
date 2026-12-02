#!/bin/bash
# Download the osxLOQ post-install bundle (osxLOQ-postinstall.tar.gz) with the GitHub CLI: from the newest osxLOQ Setup
# release that carries it (the Upstream updates workflow attaches it), checked against the SHA-256 GitHub publishes;
# else from the newest successful "macOS build + tests" run on main of github.com/Howarddj/osxLOQ.
#
#   ./get-postinstall.sh [DIR]          -> DIR/osxLOQ-postinstall.tar.gz (default: ~/Downloads); prints its path last
#
# The repository is private, so gh must be logged in (gh auth login). Without gh: open the repository's Releases (or its
# Actions tab, the newest green "macOS build + tests" run, artifact osxLOQ-postinstall-<commit>) and download it there.
set -euo pipefail
unset LD_LIBRARY_PATH LD_PRELOAD PYTHONHOME PYTHONPATH     # see make-tahoe-usb.sh
REPO=${OSXLOQ_REPO:-Howarddj/osxLOQ}
OUT=${1:-$HOME/Downloads}
die() { echo "✗ $*" >&2; exit 1; }
command -v gh >/dev/null || die "the GitHub CLI is not installed (https://cli.github.com; Arch: github-cli, Debian/Ubuntu/Fedora: gh)"
gh auth status >/dev/null 2>&1 || die "gh is not logged in: run  gh auth login"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# 1. the newest release with the bundle
read -r tag digest < <(gh api "repos/$REPO/releases?per_page=30" -q '[.[] | select(.draft | not) | select(.tag_name | startswith("apps-v"))
    | select(any(.assets[]; .name == "osxLOQ-postinstall.tar.gz"))][0]
    | "\(.tag_name) \((.assets[] | select(.name == "osxLOQ-postinstall.tar.gz")).digest // "-")"' 2>/dev/null) || true
if [ -n "${tag:-}" ] && [ "$tag" != null ]; then
    echo "== release $tag" >&2
    gh release download "$tag" -R "$REPO" -p osxLOQ-postinstall.tar.gz -D "$T" >&2 || die "download of $tag failed"
    f=$T/osxLOQ-postinstall.tar.gz
    if [ "${digest#sha256:}" != "$digest" ]; then
        [ "$(sha256 "$f")" = "${digest#sha256:}" ] || die "osxLOQ-postinstall.tar.gz from $tag does not match the SHA-256 GitHub publishes"
        echo "✓ SHA-256 matches the release" >&2
    fi
    tar -tzf "$f" | grep -qx osxLOQ/postinstall.sh || die "the downloaded bundle is incomplete"
    mkdir -p "$OUT"; cp "$f" "$OUT/osxLOQ-postinstall.tar.gz"
    echo "✓ osxLOQ post-install from release $tag" >&2
    echo "$OUT/osxLOQ-postinstall.tar.gz"; exit 0
fi
# 2. no release carries it yet: the newest successful macOS build on main
read -r id sha < <(gh run list -R "$REPO" -w "macOS build + tests" -b main -s success -L 1 --json databaseId,headSha \
                     -q '.[0] | "\(.databaseId) \(.headSha)"') || true
[ -n "${id:-}" ] || die "no successful 'macOS build + tests' run on main of $REPO"
echo "== run $id (commit ${sha:0:7}): artifact osxLOQ-postinstall-$sha" >&2
gh run download "$id" -R "$REPO" -n "osxLOQ-postinstall-$sha" -D "$T" >&2 || die "download failed (artifacts are kept 30 days: re-run the workflow if it expired)"
f=$(find "$T" -name osxLOQ-postinstall.tar.gz | head -1); [ -n "$f" ] || die "the artifact has no osxLOQ-postinstall.tar.gz"
tar -tzf "$f" | grep -qx osxLOQ/postinstall.sh || die "the downloaded bundle is incomplete"
mkdir -p "$OUT"; cp "$f" "$OUT/osxLOQ-postinstall.tar.gz"
echo "✓ osxLOQ post-install from commit ${sha:0:7}" >&2
echo "$OUT/osxLOQ-postinstall.tar.gz"
