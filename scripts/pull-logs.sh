#!/bin/bash
# Copies SlimePlay's stream records (Settings > Diagnostics) to this Mac and summarises them.
#
#   ./scripts/pull-logs.sh                     from the connected iPhone, iPad or Apple TV
#   ./scripts/pull-logs.sh --device "My iPad"   ...from that one, when more than one is connected
#   ./scripts/pull-logs.sh --mac               from the Mac app on this Mac
#   ./scripts/pull-logs.sh --simulator         from the booted simulator
#   Add --no-report to copy only.
#
# They land in logs/<device>/, which git ignores. Each is a small text file: frame rate, lost frames, network
# delay, audio gaps and warnings for one stream. No addresses, account IDs or keys are in them.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICE="" SOURCE="device" REPORT=1
while [ $# -gt 0 ]; do
	case "$1" in
		--device) DEVICE="${2:?--device needs a device name}"; shift 2 ;;
		--mac) SOURCE="mac"; shift ;;
		--simulator) SOURCE="simulator"; shift ;;
		--no-report) REPORT=0; shift ;;
		-h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "Unknown option: $1 (try --help)"; exit 1 ;;
	esac
done

PREFIX=$(cat Config/Local.xcconfig Config/App.xcconfig 2>/dev/null | sed -n 's/^BUNDLE_ID_PREFIX *= *//p' | head -1)
BUNDLE_ID="${PREFIX}.SlimePlay"
FOLDER="Library/Application Support/SlimePlay/SessionLogs"
# Apple TV has no lasting storage for apps; the records are in its Caches there
TV_FOLDER="Library/Caches/SlimePlay/SessionLogs"

case "$SOURCE" in
	mac)
		NAME="mac"
		FROM="$HOME/Library/Containers/$BUNDLE_ID/Data/$FOLDER"
		[ -d "$FROM" ] || FROM="$HOME/$FOLDER"
		;;
	simulator)
		NAME="simulator"
		FROM="$(xcrun simctl get_app_container booted "$BUNDLE_ID" data 2>/dev/null || true)/$FOLDER"
		;;
	device)
		WORK=$(mktemp -d)
		trap 'rm -rf "$WORK"' EXIT
		xcrun devicectl list devices --json-output "$WORK/devices.json" >/dev/null 2>&1 || true
		NAME=$(python3 - "$WORK/devices.json" "$DEVICE" <<'PY'
import json, sys
try:
    devices = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devices = []
wanted = sys.argv[2]
names = [d["deviceProperties"]["name"] for d in devices
         if d.get("connectionProperties", {}).get("tunnelState") != "unavailable"
         and d.get("connectionProperties", {}).get("pairingState") == "paired"]
if wanted:
    names = [n for n in names if n == wanted]
if len(names) == 1:
    print(names[0])
elif not names:
    sys.exit("No connected device found" + (f" called {wanted}" if wanted else "") + ". Unlock it and connect it, or use --mac.")
else:
    sys.exit("More than one device is connected: " + ", ".join(names) + ". Pick one with --device.")
PY
		)
		;;
esac

DEST="logs/$(printf '%s' "$NAME" | tr -c 'A-Za-z0-9._-' '_')"
mkdir -p "$DEST"

if [ "$SOURCE" = "device" ]; then
	echo "Copying from $NAME…"
	copy() {
		xcrun devicectl device copy from --device "$NAME" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
			--source "$1" --destination "$DEST" >"$WORK/copy.log" 2>&1
	}
	if ! copy "$FOLDER" && ! copy "$TV_FOLDER"; then
		echo "Couldn't copy the records. Either no stream has been recorded yet on $NAME, or it's locked."
		tail -3 "$WORK/copy.log"
		exit 1
	fi
	# devicectl copies the folder itself; lift its files up one level
	if [ -d "$DEST/SessionLogs" ]; then
		cp -f "$DEST/SessionLogs/"*.jsonl "$DEST/" 2>/dev/null || true
		rm -rf "$DEST/SessionLogs"
	fi
else
	if ! ls "$FROM"/*.jsonl >/dev/null 2>&1; then
		echo "No records found in $FROM"
		exit 1
	fi
	cp -f "$FROM"/*.jsonl "$DEST/"
fi

echo "$(ls "$DEST"/*.jsonl 2>/dev/null | wc -l | tr -d ' ') records in $DEST"
[ "$REPORT" = 1 ] && python3 scripts/session-report.py "$DEST"
