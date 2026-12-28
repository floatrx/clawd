#!/bin/bash
# Builds knob/deck. NimBLE keeps its memory in PSRAM (internal RAM is short with LVGL + BLE).
# Usage: knob/deck/build.sh [upload [port] | ota [--ble]]
set -euo pipefail
cd "$(dirname "$0")"
FQBN='esp32:esp32:esp32s3:CDCOnBoot=cdc,PSRAM=opi,FlashSize=16M,PartitionScheme=app3M_fat9M_16MB'
BUILD="${KNOB_BUILD:-/tmp/knob-build}"
FLAGS='-DCONFIG_BT_NIMBLE_MEM_ALLOC_MODE_EXTERNAL=1'
if ! OUT=$(arduino-cli compile --fqbn "$FQBN" --libraries ../libraries --build-path "$BUILD" \
  --build-property "compiler.cpp.extra_flags=$FLAGS" --build-property "compiler.c.extra_flags=$FLAGS" . 2>&1); then
  echo "$OUT" | grep -E 'error' | head -20
  exit 1
fi
echo "$OUT" | grep -E 'Sketch uses|Global variables' 
save_elf() {
  # The flashed build's ELF, named by its sha256 (the knob reports its first 8 hex in "L crash: … elf …" and in its
  # boot line): the relay turns crash addresses into function names with it. The 5 newest are kept (~30 MB each).
  ELF_DIR="$HOME/.config/orca-deck/elf"
  mkdir -p "$ELF_DIR"
  SHA=$(shasum -a 256 "$BUILD/deck.ino.elf" | cut -c1-16)
  cp "$BUILD/deck.ino.elf" "$ELF_DIR/$SHA.elf"
  ls -t "$ELF_DIR"/*.elf | tail -n +6 | while read -r old; do rm -f -- "${old:?}"; done
}
if [ "${1:-}" = ota ]; then
  # Over Wi-Fi, no cable (.work/plans/knob-ota.md): stage the .bin for the bridge (GET /api/firmware), write the offer
  # the relay sends as a U line, then wait for the knob's boot line with the new build's sha, or its refusal.
  FW="$HOME/.config/orca-deck/firmware"
  mkdir -p "$FW"
  cp "$BUILD/deck.ino.bin" "$FW/deck.bin"
  SIZE=$(stat -f %z "$FW/deck.bin")
  MD5=$(md5 -q "$FW/deck.bin")
  save_elf
  NEW=${SHA:0:8}
  LOG="$HOME/Library/Logs/knob-relay.log"
  FROM=$(wc -l < "$LOG")
  # --ble: the relay sends the image itself over Bluetooth (.work/plans/knob-ble-ota.md) — no Wi-Fi, ~2–3 min.
  VIA="" WAIT=75
  if [ "${2:-}" = --ble ]; then VIA=', "via": "ble"' WAIT=240; fi
  printf '{"size": %s, "md5": "%s", "at": %s%s}\n' "$SIZE" "$MD5" "$(date +%s)" "$VIA" > "$FW/offer.json"
  echo "ota: staged $SIZE bytes (fw $NEW)${VIA:+ for Bluetooth}, waiting for the knob…"
  for _ in $(seq 1 "$WAIT"); do
    sleep 2
    NEWS=$(tail -n +$((FROM + 1)) "$LOG")
    if echo "$NEWS" | grep -q "L crash: "; then echo "$NEWS" | grep "L crash: " | tail -1 | sed 's/.*│ L /ota: the knob /'; exit 1; fi
    if echo "$NEWS" | grep -qE "ota (refused|failed)"; then echo "$NEWS" | grep -E "ota (refused|failed)" | tail -1 | sed 's/.*│ L /ota: /'; exit 1; fi
    if echo "$NEWS" | grep -q "ota: ble transfer given up"; then echo "$NEWS" | grep "ota: ble transfer given up" | tail -1 | sed 's/^[0-9:]* //'; exit 1; fi
    # Success is a clean restart into the build (ESP.restart → "software restart"); a crash boot also says "fw …".
    # A failed OTA restarts too (to bring BLE back) and tells its failure right after the boot line: wait for it, so
    # re-offering the running build does not read as a success.
    if echo "$NEWS" | grep -q "fw $NEW [a-z0-9]*: software restart"; then
      sleep 5
      NEWS=$(tail -n +$((FROM + 1)) "$LOG")
      if echo "$NEWS" | grep -qE "ota (refused|failed)"; then echo "$NEWS" | grep -E "ota (refused|failed)" | tail -1 | sed 's/.*│ L /ota: /'; exit 1; fi
      echo "ota: the knob runs fw $NEW ($(echo "$NEWS" | grep -o "fw $NEW [a-z0-9]*" | tail -1 | cut -d' ' -f3))"; exit 0
    fi
  done
  echo "ota: no answer in $((WAIT * 2)) s — check the relay log ($LOG)"
  exit 1
fi
if [ "${1:-}" = upload ]; then
  # The relay holds the serial port: take it down for the upload, bring it back after. Since 2026-12-28 the Clawd hub
  # runs it (mac/Clawd, ~/.config/orca-deck/hub-owned.json); a pause through the hub keeps it from restarting the relay.
  CLAWD="$HOME/Applications/Clawd.app/Contents/MacOS/Clawd"
  HUB_OWNS=no
  [ -x "$CLAWD" ] && grep -q '"relay"' "$HOME/.config/orca-deck/hub-owned.json" 2>/dev/null && HUB_OWNS=yes
  AGENT="gui/$(id -u)/com.floatrx.knob-relay"
  PLIST="$HOME/Library/LaunchAgents/com.floatrx.knob-relay.plist"
  if [ "$HUB_OWNS" = yes ]; then
    "$CLAWD" --cmd pause relay 10 >/dev/null  # 10 min at most, should this script die before the resume
    sleep 7  # the hub takes a command on its 5 s tick
  else
    LOADED=$(launchctl print "$AGENT" >/dev/null 2>&1 && echo yes || echo no)
    [ "$LOADED" = yes ] && launchctl bootout "$AGENT" && sleep 1
  fi
  PORT="${2:-$(ls /dev/cu.usbmodem* 2>/dev/null | head -1)}"
  # A failed upload must still bring the relay back (2026-11-14: set -e left it booted out and the BLE link down).
  STATUS=0
  arduino-cli upload -p "$PORT" --fqbn "$FQBN" --input-dir "$BUILD" 2>&1 | tr '\r' '\n' | grep -E 'Hard resetting|rror' | tail -1 || STATUS=1
  # Always bring the relay back when it is installed, not only when it was up before: one failed bootstrap
  # (2026-11-15 22:09) otherwise left every later build seeing "not loaded" and the BLE link stayed down overnight.
  if [ "$HUB_OWNS" = yes ]; then
    "$CLAWD" --cmd resume relay >/dev/null
  elif [ -f "$PLIST" ]; then
    for _ in 1 2 3; do
      launchctl print "$AGENT" >/dev/null 2>&1 && break
      launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || sleep 1
    done
    launchctl print "$AGENT" >/dev/null 2>&1 || echo "relay agent did not come back: launchctl bootstrap gui/$(id -u) $PLIST"
  fi
  [ "$STATUS" = 0 ] || exit 1
  save_elf
  # Opening the port while the S3 is still booting wedged its USB-Serial-JTAG three times (2026-11-14): silent until
  # a power cycle, esptool included. Give it time before a test driver opens the port.
  sleep 8
fi
