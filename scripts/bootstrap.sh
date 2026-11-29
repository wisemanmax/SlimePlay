#!/bin/bash
# Run once after cloning: chiaki-ng source -> dependencies -> ChiakiCore.xcframework -> Xcode project.
# Needs: Xcode 26+, CMake, XcodeGen   (brew install cmake xcodegen)
set -euo pipefail
cd "$(dirname "$0")/.."

CHIAKI_TAG=v1.10.0

for tool in cmake xcodegen xcodebuild; do
	command -v "$tool" >/dev/null || { echo "Missing $tool. Run: brew install cmake xcodegen"; exit 1; }
done

if [ ! -d third_party/chiaki-ng/.git ]; then
	git clone --depth 1 --branch "$CHIAKI_TAG" https://github.com/streetpea/chiaki-ng.git third_party/chiaki-ng
fi
git -C third_party/chiaki-ng submodule update --init --depth 1 \
	third-party/nanopb third-party/jerasure third-party/gf-complete

[ -f Config/Local.xcconfig ] || cp Config/Local.xcconfig.example Config/Local.xcconfig

./scripts/build-deps.sh
./scripts/build-chiaki.sh
xcodegen generate
echo
echo "Done. Edit Config/Local.xcconfig with your Team ID, then: open SlimePlay.xcodeproj"
