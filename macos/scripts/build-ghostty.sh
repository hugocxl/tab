#!/bin/bash
# Builds libghostty-vt from the pinned Ghostty commit with Zig and packages it
# as vendor/GhosttyVT.xcframework for SwiftPM. Needs Zig 0.17.x and Xcode.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMMIT="0fa3d577a5614150ff8e2c152de5fb9d5c6d2dec"
SRC="$ROOT/vendor/ghostty-src"
VT="$ROOT/vendor/ghostty-vt"
OUT="$ROOT/vendor/GhosttyVT.xcframework"
OPTIMIZE="${GHOSTTY_OPTIMIZE:-ReleaseFast}"

# Ghostty's requireZig accepts any 0.17 patch release at or above 0.17.0.
ZIG_VERSION="0.17"

command -v zig > /dev/null || { echo "Error: Zig $ZIG_VERSION.x is required (brew install zig)" >&2; exit 1; }
FOUND_ZIG="$(zig version)"
if [[ ! "$FOUND_ZIG" =~ ^0\.17\.[0-9]+$ ]]; then
    echo "Error: Ghostty's pinned commit builds with Zig $ZIG_VERSION.x, found $FOUND_ZIG" >&2
    exit 1
fi

if [ ! -d "$SRC/.git" ]; then
    git clone --quiet https://github.com/ghostty-org/ghostty.git "$SRC"
fi
if ! git -C "$SRC" cat-file -e "$COMMIT^{commit}" 2> /dev/null; then
    git -C "$SRC" fetch --quiet origin "$COMMIT"
fi
git -C "$SRC" checkout --quiet --force "$COMMIT"
# Start from the pinned tree alone: no earlier patch, build output or stray file.
git -C "$SRC" reset --quiet --hard "$COMMIT"
git -C "$SRC" clean -fdxq
git -C "$SRC" apply "$VT/clear-screen.patch"

(cd "$SRC" && zig build -Demit-lib-vt=true "-Doptimize=$OPTIMIZE" -Demit-xcframework=false \
    -Dapp-runtime=none --prefix "$SRC/zig-out/install")

rm -rf "$VT/include" "$VT/lib"
cp -R "$SRC/zig-out/install/include" "$VT/include"
mkdir -p "$VT/lib"
cp "$SRC/zig-out/install/lib/libghostty-vt.a" "$VT/lib/"
cat > "$VT/include/module.modulemap" <<'MAP'
module CGhosttyVT {
    umbrella header "ghostty/vt.h"
    export *
}
MAP
rm -rf "$OUT"
xcodebuild -create-xcframework -library "$VT/lib/libghostty-vt.a" -headers "$VT/include" -output "$OUT" > /dev/null
echo "Built $OUT"
