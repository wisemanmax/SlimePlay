#!/bin/bash
# Builds libchiaki per platform into build/ChiakiCore.xcframework (OpenSSL and Opus come from SlimeDeps.xcframework).
# Run scripts/build-deps.sh first.
# Adapted from inficity/chiaki-ios (AGPL-3.0).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
source "$ROOT/scripts/platforms.sh"
CHIAKI="$ROOT/third_party/chiaki-ng"
OUT="$BUILD/ChiakiCore.xcframework"

# Public headers: chiaki headers + our umbrella header and module map
HEADERS="$BUILD/chiaki-headers"
rm -rf "$HEADERS" && mkdir -p "$HEADERS"
cp -R "$CHIAKI/lib/include/chiaki" "$HEADERS/"
rm -f "$HEADERS/chiaki/"{ffmpegdecoder,pidecoder}.h
cp "$ROOT/ChiakiCore/include/"* "$HEADERS/"

args=()
for platform in "${PLATFORMS[@]}"; do
	echo "==> libchiaki for $platform"
	work="$BUILD/$platform/chiaki"
	prefix="$BUILD/$platform/prefix"
	cmake -S "$ROOT/ChiakiCore" -B "$work" -DCMAKE_BUILD_TYPE=Release \
		$(cmake_platform_args "$platform") -DDEPS_PREFIX="$prefix" >/dev/null
	cmake --build "$work" -j"$(sysctl -n hw.ncpu)" >/dev/null
	cp "$work/include/chiaki/config.h" "$HEADERS/chiaki/config.h"
	# OpenSSL and Opus are linked once, from SlimeDeps.xcframework (shared with MoonlightCore)
	libtool -static -o "$work/libChiakiCore.a" "$work/libchiaki.a" 2>/dev/null
	args+=(-library "$work/libChiakiCore.a" -headers "$HEADERS")
done

rm -rf "$OUT"
xcodebuild -create-xcframework "${args[@]}" -output "$OUT"
echo "==> $OUT"
