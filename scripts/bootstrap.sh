#!/bin/bash
# Run once after cloning: chiaki-ng + moonlight-common-c source -> dependencies -> xcframeworks -> Xcode project.
# Needs: Xcode 26+, CMake, XcodeGen   (brew install cmake xcodegen)
set -euo pipefail
cd "$(dirname "$0")/.."

CHIAKI_TAG=v1.10.0
# moonlight-common-c has no release tags; pin the commit SlimePlay was built and tested against
MOONLIGHT_COMMIT=b618ef257573b49d779ed8bf47ff1f46deca7154

for tool in cmake xcodegen xcodebuild; do
	command -v "$tool" >/dev/null || { echo "Missing $tool. Run: brew install cmake xcodegen"; exit 1; }
done

if [ ! -d third_party/chiaki-ng/.git ]; then
	git clone --depth 1 --branch "$CHIAKI_TAG" https://github.com/streetpea/chiaki-ng.git third_party/chiaki-ng
fi
git -C third_party/chiaki-ng submodule update --init --depth 1 \
	third-party/nanopb third-party/jerasure third-party/gf-complete

ML=third_party/moonlight-common-c
if [ ! -d "$ML/.git" ]; then
	git init -q "$ML"
	git -C "$ML" remote add origin https://github.com/moonlight-stream/moonlight-common-c.git
fi
if [ "$(git -C "$ML" rev-parse HEAD 2>/dev/null)" != "$MOONLIGHT_COMMIT" ]; then
	git -C "$ML" fetch -q --depth 1 origin "$MOONLIGHT_COMMIT"
	git -C "$ML" checkout -q FETCH_HEAD
fi
git -C "$ML" submodule update --init --depth 1 enet nanors

[ -f Config/Local.xcconfig ] || cp Config/Local.xcconfig.example Config/Local.xcconfig

./scripts/build-deps.sh
./scripts/build-chiaki.sh
./scripts/build-moonlight.sh
xcodegen generate
echo
echo "Done. Edit Config/Local.xcconfig with your Team ID, then: open SlimePlay.xcodeproj"
