#!/bin/sh
# Builds the native helper into prebuilt/bsync-helper (universal when possible).
set -e
cd "$(dirname "$0")/.."
mkdir -p prebuilt

if ! command -v clang >/dev/null 2>&1; then
  echo "bsync: clang not found — install the Xcode Command Line Tools (xcode-select --install)" >&2
  exit 1
fi

FLAGS="-O2 -fobjc-arc -Wall -Wno-unused-parameter -mmacosx-version-min=11.0"
LIBS="-framework Foundation -framework CoreGraphics -framework IOKit"
OUT=prebuilt/bsync-helper

if clang $FLAGS -arch arm64 -arch x86_64 native/bsync-helper.m $LIBS -o "$OUT.tmp" 2>/dev/null; then
  :
else
  clang $FLAGS -arch arm64 native/bsync-helper.m $LIBS -o "$OUT.tmp"
fi
codesign --force --sign - "$OUT.tmp" >/dev/null 2>&1 || true
mv -f "$OUT.tmp" "$OUT"
echo "built $OUT ($(lipo -archs "$OUT"))"
