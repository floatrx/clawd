#!/bin/bash
# Builds the Clawd hub (.work/plans/clawd-hub.md) into ~/Applications/Clawd.app.
# Usage: mac/Clawd/build.sh [--install]
#   --install  also (re)load the LaunchAgent com.floatrx.clawd-hub: starts at login and is restarted after a crash
#              (a Login Item is not, and the hub will own the relay — a dead hub would take the knob link down)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HOME/Applications/Clawd.app"
LABEL=com.floatrx.clawd-hub
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/clawd-hub.log"

cd "$HERE"
swift build -c release --quiet
BIN="$(swift build -c release --show-bin-path)/Clawd"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers"
cp Info.plist "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/Clawd"
# The relay's BLE side (knob/mac/KnobRelay.swift) runs as the hub's child from Contents/Helpers, so Bluetooth is
# granted to Clawd.app (phase 5); a helper is signed before the bundle that contains it.
swiftc -O -o "$APP/Contents/Helpers/KnobRelay" "$HERE/../../knob/mac/KnobRelay.swift"
# The Apple Development identity keeps TCC grants across rebuilds (an ad-hoc signature changes every build — the
# calendar helper lost its grant that way, 2026-12-24). Looked up here, never written into the repo.
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP/Contents/Helpers/KnobRelay"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "built $APP"

[[ " $* " == *" --install "* ]] || exit 0

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# bootout returns before the job is gone; a bootstrap right after fails with "5: Input/output error".
for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break; sleep 0.5; done
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Clawd</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "installed: agent $LABEL · log $LOG"
