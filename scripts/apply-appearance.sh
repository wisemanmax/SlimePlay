#!/bin/bash
# Puts your own name and icon on the Home Screen (and in the Dock, and on Apple TV).
#
# iOS and tvOS only take an app's name and icon from the build, so "changing" them means building the app again
# with the new ones and installing it. This does that in one go.
#
#   ./scripts/apply-appearance.sh                     what you chose in Settings > Appearance on the connected iPhone/iPad
#   ./scripts/apply-appearance.sh --device "My iPad"   ...on that device, when more than one is connected
#   ./scripts/apply-appearance.sh --name "My Play" --image ~/Pictures/icon.png     without asking a device
#   ./scripts/apply-appearance.sh --reset             back to SlimePlay and its own icon
#   Add --no-install to write the name and icons only (then build any target in Xcode as usual).
#
# The name and icons land in Config/Appearance.xcconfig and Platforms/*/Custom.xcassets, which git ignores: a personal
# picture never ends up in the repository. Don't upload a build to TestFlight with artwork you don't own.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME="" IMAGE="" DEVICE="" RESET=0 INSTALL=1 HAVE_NAME=0
while [ $# -gt 0 ]; do
	case "$1" in
		--name) NAME="${2:?--name needs a name}"; HAVE_NAME=1; shift 2 ;;
		--image) IMAGE="${2:?--image needs a picture}"; shift 2 ;;
		--device) DEVICE="${2:?--device needs a device name}"; shift 2 ;;
		--reset) RESET=1; shift ;;
		--no-install) INSTALL=0; shift ;;
		-h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Unknown option: $1 (try --help)"; exit 1 ;;
	esac
done

PREFIX=$(cat Config/Local.xcconfig Config/App.xcconfig 2>/dev/null | sed -n 's/^BUNDLE_ID_PREFIX *= *//p' | head -1)
BUNDLE_ID="${PREFIX}.SlimePlay"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The iPhone or iPad to read the choice from and install on: the one named, or the only one that's reachable.
find_device() {
	xcrun devicectl list devices --json-output "$WORK/devices.json" >/dev/null 2>&1 || true
	python3 - "$WORK/devices.json" "$DEVICE" <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
wanted = sys.argv[2].strip().lower()
found = []
for device in devices:
    hardware, link = device.get("hardwareProperties", {}), device.get("connectionProperties", {})
    name = device.get("deviceProperties", {}).get("name", "").strip()
    if hardware.get("platform") != "iOS" or link.get("tunnelState") == "unavailable":
        continue
    if wanted and wanted not in (name.lower(), device.get("identifier", "").lower()):
        continue
    found.append((device["identifier"], name))
if len(found) == 1:
    print("%s\t%s" % found[0])
elif found:
    sys.stderr.write("More than one device is connected. Pick one with --device:\n")
    for _, name in found:
        sys.stderr.write("  %s\n" % name)
PY
}

DEVICE_ID="" DEVICE_NAME=""
if [ "$INSTALL" = 1 ] || { [ "$RESET" = 0 ] && [ -z "$IMAGE" ] && [ "$HAVE_NAME" = 0 ]; }; then
	FOUND=$(find_device)
	DEVICE_ID=${FOUND%%$'\t'*}
	DEVICE_NAME=${FOUND#*$'\t'}
fi

if [ "$RESET" = 1 ]; then
	rm -f Config/Appearance.xcconfig
	rm -rf Platforms/iOS/Custom.xcassets Platforms/macOS/Custom.xcassets Platforms/tvOS/Custom.xcassets
	echo "Back to SlimePlay and its own icon."
else
	# Nothing given on the command line: use what was chosen in the app on the device
	if [ -z "$IMAGE" ] && [ "$HAVE_NAME" = 0 ]; then
		[ -n "$DEVICE_ID" ] || { echo "No iPhone or iPad found. Connect one (unlocked, trusted), or pass --name and --image."; exit 1; }
		echo "Reading the name and picture chosen on $DEVICE_NAME…"
		copy() {
			xcrun devicectl device copy from --device "$DEVICE_ID" --domain-type appDataContainer \
				--domain-identifier "$BUNDLE_ID" --source "$1" --destination "$2" >/dev/null 2>&1
		}
		copy "Library/Preferences/$BUNDLE_ID.plist" "$WORK/preferences.plist" || true
		copy "Library/Application Support/CustomIcon.png" "$WORK/CustomIcon.png" || true
		[ -f "$WORK/preferences.plist" ] && NAME=$(/usr/libexec/PlistBuddy -c 'Print :appName' "$WORK/preferences.plist" 2>/dev/null || true)
		[ -f "$WORK/CustomIcon.png" ] && IMAGE="$WORK/CustomIcon.png"
		if [ -z "$NAME" ] && [ -z "$IMAGE" ]; then
			echo "Nothing is chosen in Settings > Appearance on $DEVICE_NAME yet (or the app isn't installed there)."
			exit 1
		fi
	fi

	# Keep the name to what a build setting and a file name can hold
	NAME=$(python3 -c 'import sys; print("".join(c for c in sys.argv[1] if c.isprintable() and c not in "/\\:$\";")[:30].strip())' "$NAME")
	[ -n "$NAME" ] || NAME="SlimePlay"

	{
		echo "// Written by scripts/apply-appearance.sh. Run it with --reset (or delete this file and Platforms/*/Custom.xcassets)"
		echo "// to go back to SlimePlay's own name and icon."
		echo "APP_DISPLAY_NAME = $NAME"
		if [ -n "$IMAGE" ]; then
			echo "APP_ICON = CustomAppIcon"
			echo "APP_ICON_TV = Custom App Icon & Top Shelf Image"
			# Lets the app tell whether the picture chosen in Settings is the one it was built with
			echo "APP_ICON_TAG = $(shasum -a 256 "$IMAGE" | cut -c1-16)"
		fi
	} > Config/Appearance.xcconfig

	if [ -n "$IMAGE" ]; then
		xcrun swift scripts/custom-icons.swift "$IMAGE" .
	else
		rm -rf Platforms/iOS/Custom.xcassets Platforms/macOS/Custom.xcassets Platforms/tvOS/Custom.xcassets
	fi
	echo "Name: $NAME   Icon: $([ -n "$IMAGE" ] && echo "your picture" || echo "SlimePlay's own")"
fi

xcodegen generate >/dev/null
[ "$INSTALL" = 1 ] || { echo "Written. Build any target in Xcode to use them."; exit 0; }
[ -n "$DEVICE_ID" ] || { echo "Written, but no iPhone or iPad is connected to install on. Connect one and run this again, or build in Xcode."; exit 0; }

echo "Building…"
if ! xcodebuild -project SlimePlay.xcodeproj -scheme SlimePlay -configuration Release -destination 'generic/platform=iOS' \
	-derivedDataPath build/dd-appearance -clonedSourcePackagesDirPath build/spm -skipPackagePluginValidation \
	-allowProvisioningUpdates build > "$WORK/build.log" 2>&1; then
	grep -E "error:" "$WORK/build.log" | head -20
	echo "The build failed."
	exit 1
fi
echo "Installing on $DEVICE_NAME…"
xcrun devicectl device install app --device "$DEVICE_ID" build/dd-appearance/Build/Products/Release-iphoneos/SlimePlay.app >/dev/null
echo "Done. The Home Screen shows the new name and icon (if the old icon lingers, restart the device)."
