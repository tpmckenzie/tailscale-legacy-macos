#!/bin/bash
# audit.sh — check freshly built binaries against what the old Macs provide.
#
#   scripts/audit.sh 10.9             audit out/
#   scripts/audit.sh 10.6             audit out-macos10.6/
#   scripts/audit.sh 10.9 --accept    add new symbols to the reviewed list
#
# Fails when a binary imports a symbol not in audit/symbols-<min>.txt: the
# list of imports already proven on hardware or reviewed as present in that
# release's libSystem/frameworks. A new one is the usual way a Go or
# tailscale bump breaks old Macs (dyld "Symbol not found" at launch). Check it
# exists on the target (nm recipe in doc/backport-notes.md), then shim or stub
# it in shim/stub.c, or --accept it if the target already has it.
set -euo pipefail
export LC_ALL=C

MIN="${1:?usage: audit.sh 10.9|10.6 [--accept]}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTDIR="$ROOT/out"; [ "$MIN" = 10.6 ] && OUTDIR="$ROOT/out-macos10.6"
LIST="$ROOT/audit/symbols-$MIN.txt"
status=0

# 1) deployment target stamped in the Mach-O header
for bin in tailscale tailscaled; do
    got=$(otool -l "$OUTDIR/$bin" | awk '/LC_VERSION_MIN_MACOSX/{f=1} f&&/version/{print $2; exit}')
    [ "$got" = "$MIN" ] || { echo "FAIL $bin: min macOS is '${got:-none}', want $MIN"; status=1; }
done

# 2) imported symbols vs the reviewed list
needs=$(for bin in tailscale tailscaled; do nm -u "$OUTDIR/$bin" | awk '{print $NF}'; done | sort -u)
new=$(comm -13 "$LIST" <(echo "$needs"))
if [ -n "$new" ]; then
    if [ "${2:-}" = --accept ]; then
        sort -u "$LIST" <(echo "$new") -o "$LIST"
        echo "accepted into $(basename "$LIST"):"; echo "$new" | sed 's/^/  /'
    else
        echo "FAIL new imported symbols (not yet reviewed for $MIN):"; echo "$new" | sed 's/^/  /'
        status=1
    fi
fi

# 3) dylibs: anything beyond these needs a look on the target
extra=$(otool -L "$OUTDIR/tailscaled" | tail -n +2 | awk '{print $1}' | grep -vxE \
    '/usr/lib/libSystem.B.dylib|/usr/lib/libresolv.9.dylib|/System/Library/Frameworks/(CoreFoundation|Security|IOKit).framework/Versions/A/(CoreFoundation|Security|IOKit)' || true)
[ -z "$extra" ] || { echo "FAIL new linked libraries:"; echo "$extra" | sed 's/^/  /'; status=1; }

# 4) 10.6 only: Core 2 CPUs lack POPCNT/SSE4.2. GOAMD64=v1 leaves only
#    CPU-dispatched sites; a jump well past the proven count needs a look.
if [ "$MIN" = 10.6 ]; then
    sites=$(otool -tv "$OUTDIR/tailscaled" | grep -cE 'popcnt|crc32' || true)
    echo "tailscaled POPCNT/CRC32 sites: $sites (proven builds: 237 at 1.102.4, 216 at 1.106.4)"
fi

[ $status = 0 ] && echo "audit $MIN: OK ($OUTDIR)"
exit $status
