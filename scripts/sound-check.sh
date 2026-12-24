#!/usr/bin/env bash
# Runs the headless sound recording check (Tests/SoundCheck): generated sound → a master
# with no video → M4A and WAV exports, checking times, tracks, trim and duration. Needs no
# permission and plays nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/sound-check"
MODCACHE="$ROOT/build/ModuleCache"
TARGET="$(uname -m)-apple-macos15.0"
mkdir -p "$OUT" "$MODCACHE"
export CLANG_MODULE_CACHE_PATH="$MODCACHE"

xcrun swiftc -target "$TARGET" -swift-version 6 -module-cache-path "$MODCACHE" \
  -parse-as-library -module-name TinycapCore \
  -emit-library -static -emit-module -emit-module-path "$OUT/TinycapCore.swiftmodule" \
  -o "$OUT/libTinycapCore.a" "$ROOT"/Sources/TinycapCore/*.swift

"$ROOT/scripts/build-vpx.sh"
VENDOR="$ROOT/build/vendor"
xcrun clang++ -target "$TARGET" -std=c++17 -O2 -w -I "$ROOT/Sources/VPXBridge/include" -I "$VENDOR/include" -I "$VENDOR/include/libwebm" \
  -c "$ROOT/Sources/VPXBridge/VPXBridge.cc" -o "$OUT/VPXBridge.o"

xcrun swiftc -target "$TARGET" -swift-version 6 -module-cache-path "$MODCACHE" \
  -parse-as-library -module-name SoundCheck -I "$OUT" -L "$OUT" -lTinycapCore \
  -I "$ROOT/Sources/VPXBridge/include" "$OUT/VPXBridge.o" -L "$VENDOR/lib" -lvpx -lwebm -lc++ \
  -o "$OUT/sound-check" \
  "$ROOT"/Sources/Tinycap/Export/{Exporter,MP4Exporter,SoundExporter,SizeEstimator,GIFExporter,WebMExporter,SampleBuffer+Timing}.swift \
  "$ROOT/Sources/Tinycap/Capture/CaptureFileWriter.swift" "$ROOT/Tests/SoundCheck/main.swift"

"$OUT/sound-check" "$OUT"
