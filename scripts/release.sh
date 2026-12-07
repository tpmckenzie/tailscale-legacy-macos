#!/bin/bash
# release.sh — build and package everything for one tailscale version.
#
#   scripts/release.sh [version|latest]     (default: build.sh's default)
#
# Builds the 10.9 and 10.6 flavors (each audited by build.sh), both .pkg
# installers, and the tarball, into dist/<version>/. Installing a newer pkg
# or tarball over an older one upgrades in place and keeps the node's state.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VER="${1:-}"
if [ "$VER" = latest ]; then
    VER=$(curl -fsSL https://api.github.com/repos/tailscale/tailscale/releases/latest \
        | sed -n 's/.*"tag_name": *"v\([0-9.]*\)".*/\1/p')
    [ -n "$VER" ] || { echo "could not resolve latest tailscale release"; exit 1; }
fi
VER="${VER:-$(sed -n 's/^TSVER="\${1:-\([0-9.]*\)}"$/\1/p' build.sh)}"
DIST="$ROOT/dist/$VER"
mkdir -p "$DIST"

./build.sh "$VER"
MACOS_MIN=10.6 ./build.sh "$VER"

./installer/build-pkg.sh "$VER"
MACOS_MIN=10.6 ./installer/build-pkg.sh "$VER"
mv "tailscale-$VER-macos10.9.pkg" "tailscale-$VER-macos10.6.pkg" "$DIST/"

# tarball (10.9 flavor): binaries + plist + install/uninstall scripts
TB="tailscale-$VER-darwin-amd64-macos10.9"
STAGE="$(mktemp -d)/$TB"
mkdir -p "$STAGE"
cp out/tailscale out/tailscaled deploy/com.tailscale.tailscaled.plist \
   scripts/install.sh scripts/uninstall.sh "$STAGE/"
# no ._* AppleDouble entries or xattrs in the tarball (old tar would
# extract them as stray files)
COPYFILE_DISABLE=1 tar czf "$DIST/$TB.tar.gz" --no-xattrs -C "$(dirname "$STAGE")" "$TB"
rm -rf "$(dirname "$STAGE")"

( cd "$DIST" && shasum -a 256 *.pkg *.tar.gz > SHA256SUMS )
echo
echo "release $VER ready in $DIST:"
ls -1 "$DIST"
