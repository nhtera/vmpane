#!/usr/bin/env bash
# Build the iPhone app for the simulator. Output: build/ios/VMPane.app.
# For an iPhone, open VMPane.xcodeproj, choose the VMPanePhone scheme and your team, and run it.
# Usage: scripts/build-ios.sh [Debug|Release]
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib/env.sh

config=${1:-Debug}
case "$config" in Debug|Release) ;; *) echo "usage: scripts/build-ios.sh [Debug|Release]" >&2; exit 2 ;; esac

xcodegen generate --quiet
xcodebuild -project VMPane.xcodeproj -scheme VMPanePhone -configuration "$config" \
    -derivedDataPath build/dd-ios -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -quiet build

rm -rf build/ios
mkdir -p build/ios
ditto "build/dd-ios/Build/Products/$config-iphonesimulator/VMPane.app" build/ios/VMPane.app
echo "build-ios: build/ios/VMPane.app"
