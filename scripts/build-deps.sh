#!/bin/bash
# Builds OpenSSL (libcrypto, libssl) and Opus as static libraries for every Apple slice.
# Output: build/<platform>/prefix/{include,lib}, combined into build/SlimeDeps.xcframework
# Adapted from inficity/chiaki-ios and Piggy90/chiaki-tvos (AGPL-3.0).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
SRC="$BUILD/src"
JOBS="$(sysctl -n hw.ncpu)"
source "$ROOT/scripts/platforms.sh"

OPENSSL_VER=3.5.9
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
OPUS_VER=1.5.2
OPUS_SHA256=65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1

fetch() { # url sha256 file
	local url="$1" sha="$2" file="$SRC/$3"
	if [ ! -f "$file" ]; then
		curl -fsSL -o "$file.part" "$url"
		mv "$file.part" "$file"
	fi
	echo "$sha  $file" | shasum -a 256 -c - >/dev/null
}

mkdir -p "$SRC"
fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VER/openssl-$OPENSSL_VER.tar.gz" \
	"$OPENSSL_SHA256" "openssl-$OPENSSL_VER.tar.gz"
fetch "https://downloads.xiph.org/releases/opus/opus-$OPUS_VER.tar.gz" \
	"$OPUS_SHA256" "opus-$OPUS_VER.tar.gz"

build_openssl() { # platform
	local platform="$1"
	local prefix="$BUILD/$platform/prefix"
	[ -f "$prefix/lib/libcrypto.a" ] && return
	local work="$BUILD/$platform/openssl"
	rm -rf "$work" && mkdir -p "$work"
	tar xzf "$SRC/openssl-$OPENSSL_VER.tar.gz" -C "$work" --strip-components 1
	(
		cd "$work"
		local extra=""
		local cc
		cc="$(openssl_cc "$platform")"
		# tvOS forbids fork(); HAVE_FORK=0 keeps it out of the build.
		if [ -n "$cc" ]; then export CC="$cc"; extra="-DHAVE_FORK=0"; fi
		./Configure "$(openssl_target "$platform")" no-shared no-tests no-apps no-docs no-engine no-dso no-ui-console \
			"$(min_version_flag "$platform")" $extra --prefix="$prefix" >/dev/null
		make -j"$JOBS" build_libs >/dev/null
		make install_dev >/dev/null
	)
}

build_opus() { # platform
	local platform="$1"
	local prefix="$BUILD/$platform/prefix"
	[ -f "$prefix/lib/libopus.a" ] && return
	local work="$BUILD/$platform/opus"
	rm -rf "$work" && mkdir -p "$work"
	tar xzf "$SRC/opus-$OPUS_VER.tar.gz" -C "$work" --strip-components 1
	cmake -S "$work" -B "$work/build" -DCMAKE_BUILD_TYPE=Release \
		$(cmake_platform_args "$platform") -DCMAKE_INSTALL_PREFIX="$prefix" \
		-DOPUS_BUILD_TESTING=OFF -DOPUS_BUILD_PROGRAMS=OFF -DOPUS_BUILD_SHARED_LIBRARY=OFF >/dev/null
	cmake --build "$work/build" -j"$JOBS" >/dev/null
	cmake --install "$work/build" >/dev/null
}

for p in "${PLATFORMS[@]}"; do
	echo "==> deps for $p"
	build_openssl "$p"
	build_opus "$p"
done

# One copy of OpenSSL (libcrypto + libssl) and Opus for every C library in the app (ChiakiCore, MoonlightCore).
# Each library bundling its own copy would give duplicate symbols at link time.
args=()
for p in "${PLATFORMS[@]}"; do
	prefix="$BUILD/$p/prefix"
	libtool -static -o "$BUILD/$p/libSlimeDeps.a" \
		"$prefix/lib/libcrypto.a" "$prefix/lib/libssl.a" "$prefix/lib/libopus.a" 2>/dev/null
	args+=(-library "$BUILD/$p/libSlimeDeps.a")
done
rm -rf "$BUILD/SlimeDeps.xcframework"
xcodebuild -create-xcframework "${args[@]}" -output "$BUILD/SlimeDeps.xcframework" >/dev/null
echo "==> $BUILD/SlimeDeps.xcframework"
