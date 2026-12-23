#!/bin/bash
# Builds the bridge's calendar helper as an app bundle, ~/.config/orca-deck/bin/Clawd Calendar.app (outside the repo):
# macOS asks for Calendar access in the bundle's own name (Hammerspoon's Info.plist has no calendar usage text).
set -euo pipefail
cd "$(dirname "$0")"
APP="$HOME/.config/orca-deck/bin/Clawd Calendar.app"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O next-meetings.swift -o "$APP/Contents/MacOS/next-meetings"
# Signed with the Mac's Apple Development identity when there is one: TCC keys the Calendar grant to the signature's
# requirement, and an ad-hoc signature changes with every build, so each rebuild lost the access (2026-12-24).
# The identity is looked up here, never written into the repo (it names the account).
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "built $APP"
