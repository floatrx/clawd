# Clawd hub — the Mac side of the knob in one menu-bar app

Clawd runs and watches every service the knob needs on the Mac. A puck in the menu bar shows at a glance whether
everything works; a dashboard shows each service, the knob itself and every log.

| The puck | Means |
|---|---|
| grey | the first check has not run yet |
| green | every service works |
| yellow | a warning, or something is paused |
| red + a number | that many services failed |

## What it runs and watches

| Service | Runs as | Healthy when |
|---|---|---|
| Relay — `Contents/Helpers/KnobRelay` → `knob/knob-bridge-relay.py` | the hub's child | running, and the knob's lines are fresh |
| Tunnel — `cloudflared tunnel run …` | the hub's child | running, and its last connection event is a registration |
| Apex renewal — `watch/renew-apex-watch-signing.sh` | the hub's timer, every 30 min | the watch's signature has not expired |
| Bridge — 7352 / 7353 (see § Bridge) | the hub itself | both ports listen, `/api/state` answers; warns when Clawd lacks Accessibility |
| Calendar and Wi-Fi helpers | apps opened by the bridge | their bundles are built |

The hub itself runs from the LaunchAgent `com.floatrx.clawd-hub` with `KeepAlive`: a crash brings it back, and
«Вийти» in its menu does not. Its children stop with it. When it was killed hard, the next start stops the
children it left behind, by their exact PIDs.

## Bridge

Since 2026-12-29 the hub is the bridge. It listens on 7353 (the LAN and the
tunnel, `/api/*` only, bearer token or device HMAC) and on 7352 (127.0.0.1 and ::1 only: the API, the WebSocket `/ws`,
the mock page, `/api/wifi`, `/api/enrol`). It polls Orca's `worktree.ps` every 1.5 s over Orca's runtime socket,
keeps the event log, publishes each `done` / `attention` to ntfy and writes the day file
(`~/.config/orca-deck/day/<date>.json`). Commands call Orca's RPCs; next / previous worktree, the composer's → and
Return, scrolling and media keys are key presses and need Clawd under Privacy → Accessibility.

`~/.config/orca-deck/hub-routes.json` says, per route, whether Swift answers it or the Lua bridge behind the hub
(17352 / 17353) does: all are `swift`. `bridge.json` `hubPolls: true` makes the hub the poller; the Lua bridge reads
the same key and stays idle. Pausing the bridge closes both ports and stops the poll.

```bash
Clawd=~/Applications/Clawd.app/Contents/MacOS/Clawd
$Clawd --cmd test-event attention   # a synthetic event: ntfy, the knob's and the watch's haptics
$Clawd --cmd route /api/state lua   # one route back to the Lua bridge (it must be loaded)
$Clawd --cmd poller lua             # Lua polls again: ntfy and the day file
$Clawd --cmd front off              # the hub lets 7352 / 7353 go; the Lua bridge takes them
```

## The knob card

The relay writes `~/.config/orca-deck/knob-status.json` from the knob's own lines: the link and its BLE signal and
drops, the battery (by the firmware's own curve), the uptime, the firmware build and slot, the last boot and the last
crash. The file holds no password, host or network name.

## Signals

- A failure that holds for two checks (10 s) shows one macOS banner, with «Відкрити лог»; the recovery shows one
  more, with how long it lasted.
- A failure that lasts five minutes goes to Telegram once, through `~/.claude/tg-send.sh`, and so does its recovery.
- A paused service never alerts. A pause freezes an open failure, so resuming does not announce it again.

## Pause

Each service has a pause menu: for an hour, until 08:00, or until resumed. «Пауза всього» pauses everything at once.
«Пауза, коли Мак на батареї» (off by default) pauses everything while the MacBook runs on battery and resumes on
power. A manual resume on battery holds until the Mac has been on power. Pauses survive a restart of the hub and of
the Mac.

## Logs

The dashboard switches between «Стан» and «Лог». The log shows the last 2000 lines with search, «Тільки помилки»,
«Слідкувати» and «Console». The tunnel hosts, the bridge token and the stored Wi-Fi passwords are masked before
anything is drawn.

## Build and install

```bash
mac/Clawd/build.sh             # ~/Applications/Clawd.app (also builds knob/mac/KnobRelay.swift into it)
mac/Clawd/build.sh --install   # and (re)load the LaunchAgent com.floatrx.clawd-hub
```

The bundle is signed with the Mac's Apple Development identity when there is one, so macOS permissions survive a
rebuild. macOS asks once to allow notifications.

To move a service from its LaunchAgent into the hub, or back:

```bash
Clawd=~/Applications/Clawd.app/Contents/MacOS/Clawd
$Clawd --cmd adopt relay       # the agent's plist is kept in ~/.config/orca-deck/old-agents/
$Clawd --cmd release relay     # the plist goes back to ~/Library/LaunchAgents and is loaded
```

`knob/mac/install.sh` and `watch/renew-agent.sh install` refuse while the hub owns their service.

## Commands for scripts and tests

```bash
$Clawd --cmd pause relay 10    # minutes; omit for "until resumed"
$Clawd --cmd resume relay
$Clawd --cmd restart tunnel
$Clawd --cmd pause all         # resume all
$Clawd --snapshot /tmp/shots   # menu, dashboard, log and puck states as PNGs, light and dark; nothing is clicked
```

The running hub takes a command within 5 s. `knob/deck/build.sh upload` uses `pause relay` / `resume relay` to free
the knob's USB port.

## Files

All in `~/.config/orca-deck/`:

| File | Holds |
|---|---|
| `hub.json` | pauses and the battery switch |
| `hub-owned.json` | the services the hub took over: program, environment, interval, log |
| `hub-children.json` | the children's PIDs and executables |
| `hub-alerts.json` | open failures and whether each was announced |
| `hub-command.json` | a queued `--cmd`, deleted when taken |
| `hub.lock` | one hub at a time |
| `knob-status.json` | the knob's state, written by the relay |

The hub's own log is `~/Library/Logs/clawd-hub.log`; each service keeps its log where it was.
