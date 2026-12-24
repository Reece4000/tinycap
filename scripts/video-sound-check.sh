#!/usr/bin/env bash
# Runs the headless check that sound stays in step with the picture (Tests/VideoSoundCheck):
# generated video and sound → masters where sound drops out, starts late or drifts → MP4
# exports, measuring sound against picture in each. Needs no permission and plays nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/video-sound-check"
MODCACHE="$ROOT/build/ModuleCache"
TARGET="$(uname -m)-apple-macos15.0"
mkdir -p "$OUT" "$MODCACHE"
export CLANG_MODULE_CACHE_PATH="$MODCACHE"

xcrun swiftc -target "$TARGET" -swift-version 6 -O -module-cache-path "$MODCACHE" \
  -parse-as-library -module-name TinycapCore \
  -emit-library -static -emit-module -emit-module-path "$OUT/TinycapCore.swiftmodule" \
  -o "$OUT/libTinycapCore.a" "$ROOT"/Sources/TinycapCore/*.swift

"$ROOT/scripts/build-vpx.sh"
VENDOR="$ROOT/build/vendor"
xcrun clang++ -target "$TARGET" -std=c++17 -O2 -w -I "$ROOT/Sources/VPXBridge/include" -I "$VENDOR/include" -I "$VENDOR/include/libwebm" \
  -c "$ROOT/Sources/VPXBridge/VPXBridge.cc" -o "$OUT/VPXBridge.o"

xcrun swiftc -target "$TARGET" -swift-version 6 -O -module-cache-path "$MODCACHE" \
  -parse-as-library -module-name VideoSoundCheck -I "$OUT" -L "$OUT" -lTinycapCore \
  -I "$ROOT/Sources/VPXBridge/include" "$OUT/VPXBridge.o" -L "$VENDOR/lib" -lvpx -lwebm -lc++ \
  -o "$OUT/video-sound-check" \
  "$ROOT"/Sources/Tinycap/Export/{Exporter,MP4Exporter,SoundExporter,SizeEstimator,GIFExporter,WebMExporter,SampleBuffer+Timing}.swift \
  "$ROOT/Sources/Tinycap/Capture/CaptureFileWriter.swift" "$ROOT/Tests/VideoSoundCheck/main.swift"

"$OUT/video-sound-check" "$OUT"
