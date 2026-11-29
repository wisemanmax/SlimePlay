# Shared platform settings for build-deps.sh and build-chiaki.sh. Everything is arm64 only.
# Adapted from inficity/chiaki-ios and Piggy90/chiaki-tvos (AGPL-3.0).
IOS_MIN="${IOS_MIN:-17.0}"
TVOS_MIN="${TVOS_MIN:-17.0}"
MACOS_MIN="${MACOS_MIN:-14.0}"
# Override to build fewer slices, e.g. SLIMEPLAY_PLATFORMS="appletvos" for an Apple TV-only build.
read -r -a PLATFORMS <<< "${SLIMEPLAY_PLATFORMS:-iphoneos iphonesimulator appletvos appletvsimulator macosx}"

min_version_flag() {
	case "$1" in
		iphoneos) echo "-mios-version-min=$IOS_MIN" ;;
		iphonesimulator) echo "-mios-simulator-version-min=$IOS_MIN" ;;
		appletvos) echo "-mtvos-version-min=$TVOS_MIN" ;;
		appletvsimulator) echo "-mtvos-simulator-version-min=$TVOS_MIN" ;;
		macosx) echo "-mmacosx-version-min=$MACOS_MIN" ;;
	esac
}

cmake_platform_args() {
	case "$1" in
		macosx) echo "-DCMAKE_OSX_SYSROOT=macosx -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$MACOS_MIN" ;;
		appletvos|appletvsimulator) echo "-DCMAKE_SYSTEM_NAME=tvOS -DCMAKE_OSX_SYSROOT=$1 -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$TVOS_MIN" ;;
		*) echo "-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$1 -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=$IOS_MIN" ;;
	esac
}

# OpenSSL has no tvOS target of its own; the iOS targets work when the compiler points at the tvOS SDK.
openssl_target() {
	case "$1" in
		iphoneos|appletvos) echo ios64-xcrun ;;
		iphonesimulator|appletvsimulator) echo iossimulator-arm64-xcrun ;;
		macosx) echo darwin64-arm64 ;;
	esac
}

openssl_cc() {
	case "$1" in
		appletvos) echo "xcrun -sdk appletvos cc" ;;
		appletvsimulator) echo "xcrun -sdk appletvsimulator cc" ;;
	esac
}
