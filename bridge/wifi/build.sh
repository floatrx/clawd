#!/bin/bash
# Builds the bridge's Wi-Fi helper as an app bundle, ~/.config/orca-deck/bin/Clawd Wi-Fi.app (outside the repo):
# macOS asks for Location in the bundle's own name: macOS shows the SSID only to apps with Location access.
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/.config/orca-deck/bin/Clawd Wi-Fi.app"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O current-network.swift -o "$APP/Contents/MacOS/current-network"
# Signed with the Mac's Apple Development identity when there is one: TCC keys the Location grant to the signature's
# requirement, and an ad-hoc signature changes with every build, so each rebuild lost the access (2026-12-24).
# The identity is looked up here, never written into the repo (it names the account).
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "built $APP"
