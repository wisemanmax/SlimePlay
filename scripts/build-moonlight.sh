#!/bin/bash
# Builds moonlight-common-c + ENet + nanors + SlimePlay's C helpers per platform into build/MoonlightCore.xcframework.
# Run scripts/build-deps.sh first (OpenSSL and Opus headers; the libraries themselves link from SlimeDeps.xcframework).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
source "$ROOT/scripts/platforms.sh"
ML="$ROOT/third_party/moonlight-common-c"
OUT="$BUILD/MoonlightCore.xcframework"

# The module lives in its own folder so its module map doesn't collide with ChiakiCore's when Xcode
# copies both frameworks' headers into the same include directory.
HEADERS="$BUILD/moonlight-headers"
rm -rf "$HEADERS" && mkdir -p "$HEADERS/MoonlightCore"
cp "$ML/src/Limelight.h" "$HEADERS/MoonlightCore/"
cp "$ROOT/MoonlightCore/include/"* "$HEADERS/MoonlightCore/"

args=()
for platform in "${PLATFORMS[@]}"; do
	echo "==> moonlight-common-c for $platform"
	work="$BUILD/$platform/moonlight"
	prefix="$BUILD/$platform/prefix"
	# The build folder may be shared with another checkout (a worktree links to the main one): CMake refuses a
	# folder configured from a different source tree, so start that one over.
	if [ -f "$work/CMakeCache.txt" ] && ! grep -q "^CMAKE_HOME_DIRECTORY:INTERNAL=$ROOT/MoonlightCore\$" "$work/CMakeCache.txt"; then
		rm -rf "$work"
	fi
	cmake -S "$ROOT/MoonlightCore" -B "$work" -DCMAKE_BUILD_TYPE=Release \
		$(cmake_platform_args "$platform") -DDEPS_PREFIX="$prefix" >/dev/null
	cmake --build "$work" -j"$(sysctl -n hw.ncpu)" >/dev/null
	libtool -static -o "$work/libMoonlightCore.a" "$work/libmoonlight.a" "$work/enet/libenet.a" 2>/dev/null
	args+=(-library "$work/libMoonlightCore.a" -headers "$HEADERS")
done

rm -rf "$OUT"
xcodebuild -create-xcframework "${args[@]}" -output "$OUT"
echo "==> $OUT"
