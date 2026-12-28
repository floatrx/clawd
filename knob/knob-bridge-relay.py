# /// script
# requires-python = ">=3.10"
# dependencies = ["pyserial==3.5"]
# ///
"""The knob's relay: bridge state down to the knob, the knob's commands up to the bridge.

Lines on the wire (one JSON object per line, UTF-8):
  relay → knob   S {"worktrees": [...]}    the state, trimmed to what the knob shows; sent when it changes
  relay → knob   K {"now": ms}             keepalive, every second (the knob drops a link after 3 s of silence);
                                           "now" (also in S) sets the knob's clock: Wi-Fi NTP is off on BLE
  relay → knob   D {...AgentDetail...}     the agent the knob's agent page shows (protocol.md § AgentDetail)
  relay → knob   A {"cmd", "ok", "note"}   the bridge's answer to a command
  relay → knob   M {volume, muted, output, source, title, battery, charging, cpu, tz, cs, cw, csr, cwr, mi, mm, mv}
                                           the Mac (GET /api/mac) for Clock and the Mac remote, plus tz (the Mac's UTC
                                           offset, minutes); cs / cw: Claude 5 h / week limit %; csr / cwr: minutes to
                                           their reset; mi / mm / mv: the microphone's name, muted, input level %;
                                           every MAC_S, on change
  relay → knob   X {"text"} | {"error"}    the transcript of a dictation (V lines)
  relay → knob   Y {now, wa, wo, r:[[name, [[from, to, 0|1], …]], …]}   today's Agent Day Timeline (GET /api/day):
                                           minutes of the day; 0 working, 1 needs you; every DAY_S, on change
  relay → knob   W {n:[[ssid, pass], …], lan:[url, …]}   the knob's Wi-Fi networks and the bridge's LAN URLs
                                           (GET /api/wifi, localhost only); every WIFI_S, on change; never logged
  relay → knob   P {g:[[name, [prompt, …]], …]}   the Prompt Palette (GET /api/prompts); every PROMPTS_S, on change
  relay → knob   R {e, l, p:[[key, title, checks, mine, review, rerun], …]}   PR Radar (GET /api/prs): checks
                                           ok|fail|run|none, review approved|changes|""; e: the bridge's gh error,
                                           l: loaded once; every PRS_S, on change
  relay → knob   G {a, h, s, m, mt, al, an, bd, bc, pg:[{n, i:[{k, t, d, c, b}], hd, tp, e, ht, to, last}]}   one feed app
                                           (GET /api/feeds, bridge/feeds.lua): one line per app, on change; every
                                           FEEDS_S, and at once after an "app" command
  knob → relay   V {"start":true} · V <base64 IMA-ADPCM, 16 kHz mono> · V {"end":true} | {"cancel":true}
                                           dictation audio; on end the relay asks OpenAI (gpt-4o-transcribe, key in
                                           ~/.config/orca-deck/openai.key) and answers with X
  knob → relay   C {"cmd": ...}            a command for /api/cmd; {"cmd": "detail", "id"} stays here and
                                           picks the agent whose detail the relay polls ("" stops it);
                                           {"cmd": "hello"} (KnobRelay.app, on a BLE connect) resends S and D
Any other line from the knob is its debug log.

Transports, both at once:
  --serial   the knob on USB (Espressif VID 0x303A), found and re-found by itself (default on)
  --stdio    stdin/stdout — KnobRelay.app carries these lines over BLE (knob/mac)
Logs go to stderr: with --stdio, stdout is the wire.

Run: uv run knob/knob-bridge-relay.py [--stdio] [--no-serial]   (stop it before flashing: it holds the serial port)
"""
import argparse
import base64
import hashlib
import json
import os
import pathlib
import sys
import re
import subprocess
import threading
import time
import unicodedata
import urllib.parse
import urllib.request

import serial
from serial.tools import list_ports

BRIDGE = "http://localhost:7352"
TOKEN = json.loads((pathlib.Path.home() / ".config/orca-deck/bridge.json").read_text())["token"]
ESPRESSIF_VID = 0x303A
POLL_S = 1.0
FULL_STATE_S = 30.0  # a full S even without a change, in case a line was lost
TEXT_CHARS = 100
MESSAGE_CHARS = 1200
MAC_S = 2.0
WIFI_S = 15.0  # GET /api/wifi: a network added on the Mac reaches the knob soon; a localhost call is cheap
PROMPTS_S = 30.0  # GET /api/prompts: the file is read on every call, so an edit shows up within this
PRS_S = 30.0  # GET /api/prs: the bridge asks GitHub every 60 s
MEETINGS_S = 60.0  # GET /api/meetings: the bridge reads the calendars every 2 min
FEEDS_S = 3.0  # GET /api/feeds: the bridge reads caches only; an app command asks again at once
FEEDS_ITEMS = 30
DAY_S = 60.0  # GET /api/day: the timeline moves a minute at a time  # GET /api/mac: CPU is measured between two calls, so not much faster


LOG_DAY = [""]  # the log has times only: a date line opens each new day (2026-12-25: three days read as one evening)


def log(text):
    day = time.strftime("%Y-%m-%d")
    if day != LOG_DAY[0]:
        LOG_DAY[0] = day
        print(f"── {day} ──", file=sys.stderr, flush=True)
    print(time.strftime("%H:%M:%S"), text, file=sys.stderr, flush=True)


ELF_DIR = pathlib.Path.home() / ".config/orca-deck/elf"  # build.sh upload keeps each flashed ELF here, by its sha
ADDR2LINE = next(iter(sorted(pathlib.Path.home().glob(
    "Library/Arduino15/packages/esp32/tools/esp-x32/*/bin/xtensa-esp32s3-elf-addr2line"))), None)
OFFER = pathlib.Path.home() / ".config/orca-deck/firmware/offer.json"  # build.sh ota: {"size","md5","at"[,"via"]}
FIRMWARE = OFFER.with_name("deck.bin")
OTA_CHUNK = 4096        # bytes of image per F line (base64 on the wire)
OTA_WINDOW = 16 * 1024  # the knob acks every window (ota.cpp BLE_WINDOW); the next one goes after the ack
OTA_ACK_S = 10.0        # no ack by then: resend from the last acked offset
OTA_RETRIES = 8
NOTIFY = pathlib.Path(os.environ.get("KNOB_CRASH_NOTIFY", pathlib.Path.home() / ".claude/tg-send.sh"))


STATUS_FILE = pathlib.Path.home() / ".config/orca-deck/knob-status.json"
# The knob's Li-ion curve (knob/deck/battery.cpp): rail mV → %. Above USB_MV the rail is USB, the battery charges.
BATTERY_CURVE = [(4200, 100), (4100, 90), (4000, 80), (3900, 70), (3800, 58), (3750, 50), (3700, 40), (3650, 28),
                 (3600, 18), (3500, 8), (3300, 0)]
USB_MV = 4500


def battery_percent(rail_mv):
    if rail_mv >= BATTERY_CURVE[0][0]:
        return 100
    for (hi, hi_pct), (lo, lo_pct) in zip(BATTERY_CURVE, BATTERY_CURVE[1:]):
        if rail_mv >= lo:
            return lo_pct + (hi_pct - lo_pct) * (rail_mv - lo) // (hi - lo)
    return 0


class KnobStatus:
    """The knob's state for the Clawd hub (.work/plans/clawd-hub.md § Knob status): ~/.config/orca-deck/knob-status.json,
    rewritten atomically on each L line and at most every STATUS_S on other lines. Never a password, host or SSID."""
    STATUS_S = 10.0

    def __init__(self):
        self.lock = threading.Lock()
        self.data = {"v": 1}
        self.written = 0.0
        try:  # the firmware, last boot and crash outlive a relay restart (the knob says them only at its own boot)
            previous = json.loads(STATUS_FILE.read_text())
            self.data.update({key: previous[key] for key in ("fw", "boot", "crash") if key in previous})
        except (OSError, ValueError):
            pass

    def seen(self, link, line):
        now = time.time()
        with self.lock:
            self.data.update(link=link, lastLineAt=round(now))
            if line.startswith("L bat "):
                self.parse_battery(line)
            elif line.startswith("L boot #"):
                found = re.match(r"L boot #(\d+) fw (\w+) (app\d): ([^·]+)", line)
                if found:
                    self.data["boot"] = {"n": int(found.group(1)), "reason": found.group(4).strip(), "at": round(now)}
                    self.data["fw"] = {"sha": found.group(2), "slot": found.group(3)}
            if line.startswith("L ") or now - self.written >= self.STATUS_S:
                self.write(now)

    def crashed(self, note, symbols):
        with self.lock:
            self.data["crash"] = {"note": note[:300], "symbols": symbols[:5], "at": round(time.time())}
            self.write(time.time())

    def parse_battery(self, line):
        pin = re.search(r"pin=(\d+) mV", line)
        if pin:
            rail = int(pin.group(1)) * 2  # GPIO1 reads the system rail through a /2 divider
            self.data["battery"] = {"mv": rail, "usb": rail > USB_MV,
                                    "percent": None if rail > USB_MV else battery_percent(rail)}
        up = re.search(r"up (\d+) s", line)
        if up:
            self.data["uptime"] = int(up.group(1))
        rssi = re.search(r"ble rssi (-?\d+) dBm", line)
        drops = re.search(r"drops (\d+)(?: \(([^)]*)\))?", line)
        self.data["ble"] = {"rssi": int(rssi.group(1)) if rssi else None,
                            "drops": int(drops.group(1)) if drops else None,
                            "lastDrop": drops.group(2) if drops and drops.group(2) else None}

    def write(self, now):
        self.written = now
        try:
            STATUS_FILE.parent.mkdir(parents=True, exist_ok=True)
            temp = STATUS_FILE.with_suffix(".tmp")
            temp.write_text(json.dumps(self.data, ensure_ascii=False))
            os.chmod(temp, 0o600)
            os.replace(temp, STATUS_FILE)
        except OSError as error:
            log(f"status write failed: {error}")


STATUS = KnobStatus()


def symbolize(note):
    """ "crash: … · pc 0x… · bt 0x… · elf 1a2b3c4d" → the function and file:line of each address, from the flashed
    build's ELF (matched by the sha the knob reports; a different build would name the wrong functions). """
    sha = re.search(r"elf ([0-9a-f]{8})", note)
    elf = next(iter(ELF_DIR.glob(f"{sha.group(1)}*.elf")), None) if sha else None
    addresses = re.findall(r"0x4[0-9a-f]{7}", note)  # code lives at 0x40…–0x42…; data addresses are skipped
    if not (elf and ADDR2LINE and addresses):
        return []
    out = subprocess.run([str(ADDR2LINE), "-pfiaC", "-e", str(elf), *addresses], capture_output=True, text=True,
                         timeout=10).stdout
    lines = []
    for line in out.splitlines():
        line = re.sub(r"\S*/esp-idf/", "esp-idf/", line)  # the CI build path of the SDK: noise
        line = re.sub(r"\S*/knob/deck/", "", line)  # the repo path, not the whole home directory
        line = re.sub(r"\S*/knob/libraries/", "", line)
        # Drop only addresses with no function at all ("0x…: ?? ??:0"); a ROM / blob function without a file
        # ("r_lld_… at ??:?") still names where it happened (2026-12-23: the BLE controller crash showed nothing).
        if not re.search(r": \?\? ", line) and line.strip() not in lines:  # the PC is also the backtrace's first entry
            lines.append(line.strip())
    return lines[:10]


def report_crash(name, note):
    """A crash line from the knob: logged with the symbols, and sent to Telegram (KNOB_CRASH_NOTIFY, default the
    owner's tg-send.sh); a missing notifier only logs."""
    symbols = symbolize(note)
    STATUS.crashed(note, symbols)
    for line in symbols:
        log(f"knob ({name}) │   {line}")
    if not NOTIFY.exists():
        return
    import html
    text = "<b>Clawd crashed</b>\n<code>" + html.escape(note) + "</code>"
    if symbols:
        text += "\n<pre>" + html.escape("\n".join(symbols)) + "</pre>"
    elif "elf " in note:
        text += "\n<i>no matching ELF on the Mac: addresses only</i>"
    # launchd gives the relay PATH=/usr/bin:/bin:…, and tg-send.sh runs pnpm / node: without these the send failed
    # silently (2026-12-23, the first crash report never arrived).
    home = pathlib.Path.home()
    env = dict(os.environ, PATH=os.pathsep.join([str(home / "Library/pnpm/bin"), "/opt/homebrew/bin", "/usr/local/bin",
                                                  os.environ.get("PATH", "/usr/bin:/bin")]))
    try:
        done = subprocess.run([str(NOTIFY), text], env=env, capture_output=True, text=True, timeout=60)
        if done.returncode != 0:
            log(f"crash notify failed: exit {done.returncode} {(done.stderr or done.stdout).strip()[-200:]}")
        else:
            log("crash notify: sent")
    except (OSError, subprocess.TimeoutExpired) as error:
        log(f"crash notify failed: {error}")


def bridge(method, path, body=None):
    request = urllib.request.Request(BRIDGE + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None,
                                     headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=5) as response:
        return json.loads(response.read())


# Dictation → text lives in knob_dictation.py: the bridge runs the same code for a remote dictation (POST /api/voice).
from knob_dictation import adpcm_to_wav, transcribe  # noqa: E402



def until_minutes(iso):
    """Minutes from now until an ISO time ("2026-11-15T18:00:00.14+00:00"); None when there is none."""
    if not iso:
        return None
    try:
        from datetime import datetime, timezone
        return max(0, int((datetime.fromisoformat(iso.replace("Z", "+00:00")) - datetime.now(timezone.utc)).total_seconds() // 60))
    except ValueError:
        return None


def trim(state):
    """Keeps what the knob shows, so a line stays a few KB."""
    keep_agent = ("id", "kind", "chat", "bucket", "tool", "since")
    worktrees = []
    for w in state.get("worktrees", []):
        agents = []
        for a in w.get("agents", []):
            agent = {k: a[k] for k in keep_agent if k in a}
            agent["last"] = (a.get("last") or "")[:TEXT_CHARS]
            agent["prompt"] = (a.get("prompt") or "")[:TEXT_CHARS]
            agents.append(agent)
        worktrees.append({"id": w.get("id"), "name": w.get("name"), "repo": w.get("repo"),
                          "active": w.get("active", False), "agents": agents})
    return {"worktrees": worktrees}


def trim_detail(detail):
    keep = {k: detail[k] for k in ("id", "bucket", "next", "question") if k in detail}
    keep["message"] = (detail.get("message") or "")[:MESSAGE_CHARS]
    return keep


# The knob's fonts (knob/deck/deck_*.c, Montserrat + a few symbols) have ~300 glyphs; anything else draws as a box
# (user, 2026-11-16: «замість символа тупо квадратик»). Every text going down is mapped to what they have: the
# glyph list is read from the font file itself, so it cannot drift from the firmware.
FONT_FILE = pathlib.Path(__file__).resolve().parent / "deck" / "deck_16.c"
try:
    KNOB_GLYPHS = {int(h, 16) for h in re.findall(r"/\* U\+([0-9A-F]+) ", FONT_FILE.read_text())}
except OSError:
    KNOB_GLYPHS = set(range(0x20, 0x7F))
GLYPH_MAP = {
    "✅": "✓", "✔": "✓", "☑": "✓", "🟢": "●", "❌": "✗", "✖": "✗", "❎": "✗", "⛔": "✗", "🚫": "✗", "🔴": "●",
    "🟡": "●", "🟠": "●", "⚪": "●", "⚫": "●", "🔵": "●", "⚠": "!", "❗": "!", "❕": "!", "‼": "!!", "❓": "?",
    "❔": "?", "⏸": "||", "⏯": "▶", "▶": "▶", "⏹": "■", "⏺": "●", "⭐": "*", "★": "*", "☆": "*", "➜": "→",
    "➡": "→", "⇒": "→", "⟶": "→", "↪": "→", "←": "<-", "⇐": "<-", "⬅": "<-", "↔": "<->", "⬆": "↑", "⬇": "↓",
    "↗": "↗", "≈": "~", "≤": "<=", "≥": ">=", "≠": "!=", "×": "×", "÷": "/", "…": "…", "─": "-", "━": "-",
    "│": "|", "┃": "|", "├": "|", "└": "'", "┌": ",", "═": "=", "▪": "•", "◦": "•", "∙": "•", "‣": "•", "⁃": "-",
    "‐": "-", "‑": "-", "′": "’", "″": "”", "\u00a0": " ", "\u2009": " ", "\u200a": " ", "\u202f": " ",
}
DROP = re.compile("[\ufe0e\ufe0f\u200b-\u200d\u2060\U0001f3fb-\U0001f3ff]")


def drawable(text):
    return all(ord(c) < 0x7F or ord(c) in KNOB_GLYPHS for c in text)


def knob_text(text):
    """`text` with only what the knob's fonts can draw: known symbols mapped, emoji and other strays dropped."""
    if not isinstance(text, str) or drawable(text):
        return text
    out = []
    for ch in DROP.sub("", text):
        if ord(ch) < 0x7F or ord(ch) in KNOB_GLYPHS:
            out.append(ch)
        elif ch in GLYPH_MAP and drawable(GLYPH_MAP[ch]):
            out.append(GLYPH_MAP[ch])
        else:
            plain = "".join(c for c in unicodedata.normalize("NFKD", ch) if not unicodedata.combining(c))  # ǵ → g, ﬁ → fi
            if plain and drawable(plain) and unicodedata.category(ch)[0] == "L":
                out.append(plain)
            elif unicodedata.category(ch)[0] in "LN":
                out.append("?")  # a letter the knob cannot draw: a visible gap, not a box
            # symbols and emoji: gone
    return re.sub(r"(^|\n) +| {2,}", lambda m: m.group(1) if m.group(1) or m.start() == 0 else " ", "".join(out))


# Fields that the knob sends back as they are (ids, keys, paths): never rewritten.
KEEP_FIELDS = {"id", "k", "key", "worktreeId", "agentId", "itemId"}


def knob_safe(value, field=""):
    if isinstance(value, str):
        return value if field in KEEP_FIELDS else knob_text(value)
    if isinstance(value, list):
        return [knob_safe(v, field) for v in value]
    if isinstance(value, dict):
        return {k: knob_safe(v, k) for k, v in value.items()}
    return value


FEEDS_DUE = threading.Event()  # an "app" command ran: the feeds change now, not in FEEDS_S


def feed_lines(feeds):
    """One G line per feed app, trimmed so a line stays a few KB."""
    out = []
    for f in feeds:
        pages = []
        for p in (f.get("pg") or [])[:6]:
            page = {k: p[k] for k in ("n", "hd", "tp", "e", "ht", "to", "last") if p.get(k) not in (None, "")}
            page["i"] = [{k: v for k, v in i.items() if v not in (None, "")} for i in (p.get("i") or [])[:FEEDS_ITEMS]]
            pages.append(page)
        line = {"a": f["a"], "h": (f.get("h") or "")[:40], "s": (f.get("s") or "")[:60], "pg": pages}
        if f.get("m"):
            line["m"], line["mt"] = f["m"][:120], f.get("mt", 0)
        if f.get("bd"):
            line["bd"], line["bc"] = int(f["bd"]), int(f.get("bc") or 0xFF7A1A)
        if f.get("al"):
            line["al"], line["an"] = f["al"][:80], f.get("an", 0)
        out.append(encode("G", line))
    return out


def encode(kind, payload):
    if kind != "W":  # Wi-Fi names and passwords go exactly as they are
        payload = knob_safe(payload)
    return (kind + " " + json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


class Link:
    """One way to reach the knob. Subclasses provide write() and feed lines to on_line()."""

    name = "link"

    def __init__(self):
        self.lock = threading.Lock()
        self.alive = True
        self.watch = ""          # the agent whose detail the knob wants
        self.last_detail = None
        self.detail_error = None  # (agent id, error) of the last failed detail fetch, logged once
        self.last_state = None
        self.last_full = 0.0
        self.last_extra = {}     # the last M / Y / P / R line sent, by letter (G: by app): each goes again only on change
        self.voice = None        # dictation audio (ADPCM bytes) between V start and V end
        self.ota_busy = False    # a BLE OTA transfer runs on this link: the poll loop sends it nothing else
        self.ota_at = -1         # the knob's last `O {"at":N}`
        self.ota_ack = threading.Event()

    def send(self, data):
        with self.lock:
            self.write(data)

    def on_voice(self, body):
        if body.startswith("{"):
            event = json.loads(body)
            if event.get("start"):
                self.voice = bytearray()
            elif event.get("cancel"):
                self.voice = None
                log(f"{self.name}: dictation cancelled")
            elif event.get("end") and self.voice is not None:
                audio, self.voice = bytes(self.voice), None
                threading.Thread(target=self.finish_dictation, args=(audio,), daemon=True).start()
        elif self.voice is not None:
            self.voice += base64.b64decode(body)

    def finish_dictation(self, audio):
        started = time.time()
        text, error = transcribe(adpcm_to_wav(audio))
        log(f"{self.name}: dictation {len(audio) * 2 / 16000:.1f} s → {'error: ' + error if error else f'{len(text)} chars'}"
            f" in {time.time() - started:.1f} s")  # the text itself stays out of the log
        self.send(encode("X", {"error": error} if error else {"text": text}))

    def on_line(self, line):
        if line.startswith("O "):  # a BLE OTA ack: how many image bytes the knob holds
            try:
                self.ota_at = int(json.loads(line[2:])["at"])
                self.ota_ack.set()
            except (ValueError, KeyError, TypeError):
                log(f"{self.name}: garbled ota ack")
            return
        if line.startswith("V "):
            try:
                self.on_voice(line[2:])
            except Exception as error:  # a damaged line: the transcript may lose a word, the stream goes on
                log(f"{self.name}: voice line dropped: {error}")
            return
        if line.startswith("E "):  # the knob's own key (.work/plans/knob-device-key.md): to the bridge, never to the log
            try:
                key = json.loads(line[2:])
                answer = bridge("POST", "/api/enrol", {"id": key.get("id"), "key": key.get("key")})
                log(f"{self.name}: knob {key.get('id')} enrol → {'ok' if answer.get('ok') else answer.get('error')}")
            except urllib.error.HTTPError as error:
                log(f"{self.name}: knob enrol → HTTP {error.code}")
            except Exception as error:
                log(f"{self.name}: knob enrol failed: {type(error).__name__}")
            return
        if not line.startswith("C "):
            if line:
                log(f"knob ({self.name}) │ {line}")
                STATUS.seen(self.name, line)
                if line.startswith("L crash: "):
                    threading.Thread(target=report_crash, args=(self.name, line[2:]), daemon=True).start()
            return
        try:
            command = json.loads(line[2:])
        except json.JSONDecodeError:
            log(f"{self.name}: garbled command line")
            return
        if command.get("cmd") == "detail":
            self.watch = command.get("id") or ""
            self.last_detail = None
            return
        if command.get("cmd") == "hello":  # a fresh BLE connection: send everything again at once
            self.last_state = self.last_detail = None
            self.last_extra = {}
            return
        try:
            ack = bridge("POST", "/api/cmd", command)
        except Exception as error:  # the bridge is down
            ack = {"cmd": command.get("cmd", "?"), "ok": False, "note": str(error)[:80]}
        log(f"{self.name}: cmd {command.get('cmd')} → ok={ack.get('ok')} {ack.get('note') or ''}")
        if command.get("cmd") == "app":
            FEEDS_DUE.set()
        self.send(encode("A", ack))

    def send_firmware(self, offer):
        """`build.sh ota --ble` (.work/plans/knob-ble-ota.md): the image itself over this link, in acked windows."""
        image = FIRMWARE.read_bytes()
        size, started, at, retries, shown = len(image), time.time(), -1, 0, -1
        if size != int(offer["size"]) or hashlib.md5(image).hexdigest() != str(offer["md5"]):
            log("ota: the staged image does not match its offer — not sent")
            return
        self.ota_busy = True
        try:
            while at < size:
                self.ota_ack.clear()
                if at < 0:
                    self.send(encode("U", {"size": size, "md5": str(offer["md5"]), "via": "ble"}))
                else:
                    end = min(size, (at // OTA_WINDOW + 1) * OTA_WINDOW)
                    for offset in range(at, end, OTA_CHUNK):
                        piece = image[offset:min(offset + OTA_CHUNK, end)]
                        self.send(b"F %d " % offset + base64.b64encode(piece) + b"\n")
                if self.ota_ack.wait(OTA_ACK_S) and self.ota_at > at:
                    at, retries = self.ota_at, 0
                    if at * 10 // size != shown:
                        shown = at * 10 // size
                        log(f"ota: {at * 100 // size}% over {self.name}")
                else:
                    retries += 1
                    if self.ota_at >= 0:
                        at = self.ota_at  # the knob said where it is (a nack): go on from there
                    if retries > OTA_RETRIES:
                        log(f"ota: ble transfer given up at {max(at, 0)} of {size} bytes")
                        return
            spent = time.time() - started
            log(f"ota: {size} bytes sent over {self.name} in {spent:.0f} s ({size / 1024 / max(spent, 0.1):.1f} KB/s)")
        finally:
            self.ota_busy = False
            self.last_state = None  # everything again after the pause
            self.last_extra = {}

    def tick(self, state_line, extra_lines=()):
        """Called once per poll with the encoded state and the extra lines (M, Y, P, R) there are."""
        now = time.time()
        for line in extra_lines:
            key = line[:line.find(b",")] if line and line[:1] == b"G" else line[:1] if line else None
            if line and line != self.last_extra.get(key):
                self.send(line)
                self.last_extra[key] = line
        if state_line != self.last_state or now - self.last_full >= FULL_STATE_S:
            # "now" goes in after the comparison: the clock alone must not count as a change.
            self.send(state_line[:-2] + f',"now":{int(now * 1000)}}}\n'.encode())
            self.last_state, self.last_full = state_line, now
        else:
            self.send(encode("K", {"now": int(time.time() * 1000)}))
        if self.watch:
            try:
                detail = encode("D", trim_detail(bridge("GET", "/api/agent?id=" + urllib.parse.quote(self.watch))))
            except Exception as error:
                # Once per agent and error, not every second: a watched agent the bridge does not know (closed, or the
                # demo bridge) wrote 2917 identical lines on 2026-12-23.
                if self.detail_error != (self.watch, str(error)):
                    self.detail_error = (self.watch, str(error))
                    log(f"{self.name}: detail failed: {error} (logged once until it recovers)")
                return
            if self.detail_error:
                log(f"{self.name}: detail back")
                self.detail_error = None
            if detail != self.last_detail:
                self.send(detail)
                self.last_detail = detail


class SerialLink(Link):
    name = "usb"

    def __init__(self, device):
        super().__init__()
        # DTR/RTS stay low: toggling them through the USB-Serial-JTAG unit resets the ESP32-S3.
        self.port = serial.Serial()
        self.port.port, self.port.baudrate, self.port.timeout = device, 115200, 0.1
        self.port.dtr = self.port.rts = False
        self.port.open()
        threading.Thread(target=self.reader, daemon=True).start()

    def write(self, data):
        self.port.write(data)

    def reader(self):
        buffer = b""
        while self.alive:
            try:
                buffer += self.port.read(4096)
            except serial.SerialException as error:
                log(f"usb read failed: {error}")
                self.alive = False
                return
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                self.on_line(raw.decode("utf-8", "replace").rstrip("\r"))

    def close(self):
        self.alive = False
        try:
            self.port.close()
        except Exception:
            pass


class StdioLink(Link):
    name = "ble"

    def __init__(self):
        super().__init__()
        threading.Thread(target=self.reader, daemon=True).start()

    def write(self, data):
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()

    def reader(self):
        for raw in sys.stdin.buffer:
            self.on_line(raw.decode("utf-8", "replace").rstrip("\r\n"))
        log("stdin closed: the app is gone")
        self.alive = False


def find_port():
    for port in list_ports.comports():
        if port.vid == ESPRESSIF_VID:
            return port.device
    return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--stdio", action="store_true", help="carry lines over stdin/stdout (KnobRelay.app)")
    parser.add_argument("--no-serial", action="store_true", help="do not look for the knob on USB")
    args = parser.parse_args()
    # KNOB_RELAY_NO_SERIAL=1 (the LaunchAgent's environment) leaves the USB port to a test driver (knob/test).
    args.no_serial = args.no_serial or os.environ.get("KNOB_RELAY_NO_SERIAL") == "1"

    links = []
    if args.stdio:
        links.append(StdioLink())
    usb = None
    last_scan = 0.0
    mac_line, mac_at = None, 0.0
    day_line, day_at = None, -DAY_S
    prompts_line, prompts_at = None, -PROMPTS_S
    wifi_line, wifi_at = None, -WIFI_S
    prs_line, prs_at = None, -PRS_S
    meetings_line, meetings_at = None, -MEETINGS_S
    feeds_lines, feeds_at = [], -FEEDS_S
    offer_sent = OFFER.stat().st_mtime if OFFER.exists() else 0.0  # an old offer is never re-sent at start
    while True:
        if args.stdio and not links[0].alive:
            sys.exit(0)  # the app closed our stdin: it restarts us with the BLE link
        if not args.no_serial and usb is None and time.time() - last_scan >= 2:
            last_scan = time.time()
            device = find_port()
            if device:
                try:
                    usb = SerialLink(device)
                    links.append(usb)
                    log(f"knob on {device}")
                except serial.SerialException as error:
                    log(f"cannot open {device}: {error}")
        try:
            state = trim(bridge("GET", "/api/state"))
            state_line = encode("S", state)
        except Exception as error:
            log(f"bridge: {error}")
            time.sleep(POLL_S)
            continue
        if links and time.time() - mac_at >= MAC_S:
            mac_at = time.time()
            try:
                mac = bridge("GET", "/api/mac")
                payload = {k: mac[k] for k in ("volume", "muted", "battery", "charging", "cpu") if k in mac}
                payload["output"] = (mac.get("output") or "")[:40]
                playing = mac.get("playing") or {}
                payload["source"] = playing.get("source", "")
                payload["title"] = (playing.get("title") or "")[:100]
                payload["fe"] = (mac.get("focusError") or "")[:80]  # the Focus Shortcut failed: say why
                claude = mac.get("claude") or {}
                for key, field in (("session", "cs"), ("week", "cw")):  # Claude plan limits, %
                    if claude.get(key) is not None:
                        payload[field] = claude[key]
                payload["csv"] = claude.get("weekSeverity") or ""  # normal / warning / critical
                payload["cmod"] = "|".join(f"{m['name']} {m['percent']}" for m in claude.get("models") or [])
                payload["cbd"] = "|".join(f"{r['name']} {r['percent']}" for r in claude.get("breakdown") or [])
                for key, field, unit in (("sessionResets", "csr", 60), ("weekResets", "cwr", 60)):  # minutes left
                    left = until_minutes(claude.get(key))
                    if left is not None:
                        payload[field] = left
                payload["mi"] = (mac.get("mic") or "")[:40]  # the Mic Mute app
                payload["mm"] = bool(mac.get("micMuted"))
                if mac.get("micVolume") is not None:
                    payload["mv"] = mac["micVolume"]
                payload["tz"] = time.localtime().tm_gmtoff // 60  # the knob keeps UTC; its Clock shows the Mac's time
                mac_line = encode("M", payload)
            except Exception as error:  # an older bridge without /api/mac: the knob's Clock shows the time only
                log(f"mac: {error}")
                mac_line = None
        if links and time.time() - day_at >= DAY_S:
            day_at = time.time()
            try:
                day = bridge("GET", "/api/day")
                rows = [[r["name"][:24], [[s[0], s[1], 1 if s[2] == "a" else 0] for s in r["spans"][-60:]]]
                        for r in day.get("rows", [])]
                day_line = encode("Y", {"now": day["now"], "wa": day["waited"], "wo": day["worked"], "r": rows})
            except Exception as error:  # an older bridge: no timeline
                log(f"day: {error}")
                day_line = None
        if links and time.time() - wifi_at >= WIFI_S:
            wifi_at = time.time()
            try:
                wifi = bridge("GET", "/api/wifi")
                nets = wifi.get("networks") if isinstance(wifi.get("networks"), list) else []
                lan = wifi.get("lan") if isinstance(wifi.get("lan"), list) else []
                payload = {"n": [[n["ssid"], n.get("pass", "")] for n in nets[:8]], "lan": lan[:4]}
                if isinstance(wifi.get("remote"), str):  # the tunnel's base URL for remote mode (knob-remote.md)
                    payload["r"] = wifi["remote"]
                wifi_line = encode("W", payload)
            except Exception as error:  # an older bridge: the knob keeps what it has
                log(f"wifi: {type(error).__name__}")  # never the body: it carries passwords
                wifi_line = None
        if links and time.time() - prompts_at >= PROMPTS_S:
            prompts_at = time.time()
            try:
                groups = bridge("GET", "/api/prompts").get("groups") or []
                prompts_line = encode("P", {"g": [[g["name"][:24], [p[:200] for p in g["prompts"][:12]]] for g in groups[:6]]})
            except Exception as error:  # an older bridge: no palette
                log(f"prompts: {error}")
                prompts_line = None
        if links and time.time() - prs_at >= PRS_S:
            prs_at = time.time()
            try:
                radar = bridge("GET", "/api/prs")
                prs_line = encode("R", {"e": (radar.get("error") or "")[:60], "l": bool(radar.get("loaded")), "p": [
                    [p["key"][:60], p["title"][:60], p["checks"], bool(p["mine"]), p.get("review") or "", bool(p["rerun"])]
                    for p in (radar["prs"] if isinstance(radar.get("prs"), list) else [])[:10]]})
            except Exception as error:  # an older bridge: no radar
                log(f"prs: {error}")
                prs_line = None
        if links and time.time() - meetings_at >= MEETINGS_S:
            meetings_at = time.time()
            try:  # N: the next meetings — [id, title, start ms, end ms, calendar, has a link]; never logged
                cal = bridge("GET", "/api/meetings")
                meetings_line = encode("N", {"e": (cal.get("error") or "")[:60], "l": bool(cal.get("loaded")), "m": [
                    [m["id"][:80], (m.get("title") or "")[:60], int(m["start"]), int(m["end"]), (m.get("calendar") or "")[:24],
                     bool(m.get("link"))]
                    for m in (cal["meetings"] if isinstance(cal.get("meetings"), list) else [])[:6]]})
            except Exception as error:  # an older bridge: no meetings
                log(f"meetings: {type(error).__name__}")
                meetings_line = None
        if links and (time.time() - feeds_at >= FEEDS_S or FEEDS_DUE.is_set()):
            if FEEDS_DUE.is_set():
                time.sleep(0.4)  # the action's own result (a note, a mark in todo.md) lands first
                FEEDS_DUE.clear()
            feeds_at = time.time()
            try:
                feeds_lines = feed_lines(bridge("GET", "/api/feeds").get("feeds") or [])
            except Exception as error:  # an older bridge: no feed apps
                log(f"feeds: {error}")
                feeds_lines = []
        if OFFER.exists() and OFFER.stat().st_mtime > offer_sent:  # a new OTA build staged: offer it once
            live = [link for link in links if link.alive]
            if live:
                offer_sent = OFFER.stat().st_mtime
                try:
                    offer = json.loads(OFFER.read_text())
                    if offer.get("via") == "ble":  # the image goes over this link itself, in its own thread
                        link = next((x for x in live if x.name == "ble"), live[0])
                        threading.Thread(target=link.send_firmware, args=(offer,), daemon=True).start()
                        log(f"ota: sending {offer['size']} bytes over {link.name}")
                    else:
                        line = encode("U", {"size": int(offer["size"]), "md5": str(offer["md5"])})
                        live[0].send(line)  # one link is enough: the knob downloads over Wi-Fi either way
                        log(f"ota: offered {offer['size']} bytes over {live[0].name}")
                except Exception as error:
                    log(f"ota: offer failed: {error}")
        for link in list(links):
            if link.ota_busy:
                continue
            try:
                link.tick(state_line, (mac_line, day_line, prompts_line, prs_line, meetings_line, wifi_line, *feeds_lines))
            except Exception as error:  # a write failed: the cable is out
                log(f"{link.name}: {error}")
                link.alive = False
            if not link.alive and link is usb:
                usb.close()
                links.remove(usb)
                usb = None
                log("knob gone from usb")
        FEEDS_DUE.wait(POLL_S)  # an app command cuts the wait short


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
