// Wi-Fi link: HTTP straight to the bridge, the fallback when BLE and USB are both gone for 10 s
// (Settings → Wi-Fi: off / fallback). Wi-Fi and BLE share one radio, so Wi-Fi is off while a relay link lives.
#include "deck.h"
#include <WiFi.h>
#include <HTTPClient.h>
#include <ESPmDNS.h>
#include <NetworkClientSecure.h>
#include "mbedtls/base64.h"
#include <algorithm>
#include "secrets.h"  // BRIDGE_URL; the bridge token is not used here (device_key.cpp)

#define FALLBACK_AFTER_MS 10000
// Until the first BLE / USB link since boot, the fallback comes sooner: at boot BLE connects in ~2-6 s when the Mac is
// near (relay log, 2026-12-24), so 6 s does not race it. After any link the 10 s stay: a reconnect takes ~3 s and a
// Wi-Fi join next to it dropped BLE (2026-12-09). .work/plans/knob-wifi-auto.md § C.
#define BOOT_FALLBACK_MS 6000
#define FAILS_TO_REPORT 3  // a weak signal breaks single polls; report only after this many in a row

static int fails_in_row = 0;
static volatile int wifi_reason = 0;
static bool ever_joined = false;
static int last_rssi = 0;
static String ssid, pass;
static std::vector<String> bridge_urls;
static size_t url_at = 0;  // the bridge address in use; a failed poll moves to the next
static bool radio_on = false;
static bool mdns_on = false;

// Remote mode (.work/plans/knob-remote.md): the Mac is far, the knob reaches the bridge through the tunnel over HTTPS. TLS
// needs ~48 KB of internal RAM, which exists only with BLE released (measured: 24 KB left), so BLE goes until a restart.
// One TLS client for the whole session (HTTP/1.1 keep-alive): a fresh handshake costs ~2 s.
static volatile bool remote_wanted = false, remote_on = false, remote_auto = false;  // auto: entered by the fallback
static String remote_base;
static NetworkClientSecure *tls_client = nullptr;
static HTTPClient *tls_http = nullptr;
#define REMOTE_POLL_MS 2500
#define HOME_CHECK_MS 120000

void wifi_remote_request()  // any task: the Settings row, or the fallback that cannot reach the bridge on this network
{
  if (wifi_store_remote().length()) remote_wanted = true;
}

// Tests: remote mode as the fallback would choose it, so the home check may end it (T remote auto).
void wifi_remote_test_auto()
{
  remote_auto = true;
  wifi_remote_request();
}

bool wifi_remote_on() { return remote_on; }

void wifi_remote_tick()  // LVGL task: BLE is released here, never from a link task
{
  if (!remote_wanted || remote_on) return;
  ble_release();
  remote_base = wifi_store_remote();
  remote_on = true;
  Serial.println("remote: on · BLE released until a restart");
}

static HTTPClient &remote_http()
{
  if (!tls_client) {
    tls_client = new NetworkClientSecure();
    tls_client->useBuiltinCACertBundle();  // Cloudflare's chain is verified; the HMAC signature still rides on top
    tls_http = new HTTPClient();
    tls_http->setReuse(true);
  }
  return *tls_http;
}

// Remote mode only: is the home bridge on this network? Then a restart brings BLE and the LAN back.
static bool home_bridge_seen()
{
  if (!mdns_on) mdns_on = MDNS.begin("clawd-knob");
  if (!mdns_on) return false;
  return MDNS.queryService("clawd", "tcp") > 0;
}

// Remote mode on another network (a phone's hotspot): is the home network on the air? mDNS cannot see it from here,
// so the knob scans (a few seconds; the TLS session survives it). -82 dBm: a home network barely heard from the
// street would restart the knob into a link it cannot keep.
static bool home_network_heard()
{
  String home = wifi_store_home();
  if (!home.length() || WiFi.SSID() == home) return false;
  int n = WiFi.scanNetworks();
  bool heard = false;
  for (int i = 0; i < n; i++) heard |= WiFi.SSID(i) == home && WiFi.RSSI(i) > -82;
  WiFi.scanDelete();
  return heard;
}

// The bridge publishes `_clawd._tcp` (bridge.lua, .work/plans/knob-wifi-auto.md § B): ask the network for it, so a
// Mac whose IP changed since the last BLE session is still found. The found URL goes first; the stored LAN list and
// BRIDGE_URL stay behind it. Blocks this task for up to ~3 s; the address is never logged.
static void find_bridge()
{
  if (!mdns_on) mdns_on = MDNS.begin("clawd-knob");
  if (!mdns_on) return;
  int n = MDNS.queryService("clawd", "tcp");
  for (int i = 0; i < n; i++) {
    IPAddress ip = MDNS.address(i);
    // The service answer can come without its A record (seen 2026-12-24: "1 found", address 0.0.0.0): ask for the host.
    if (ip == IPAddress(0, 0, 0, 0) && MDNS.hostname(i).length()) ip = MDNS.queryHost(MDNS.hostname(i), 2000);
    if (ip == IPAddress(0, 0, 0, 0) || ip[0] == 127) continue;
    String url = "http://" + ip.toString() + ":" + String(MDNS.port(i));
    bridge_urls.erase(std::remove(bridge_urls.begin(), bridge_urls.end(), url), bridge_urls.end());
    bridge_urls.insert(bridge_urls.begin(), url);
    url_at = 0;
    Serial.println("wifi: bridge via mdns");
    return;
  }
  Serial.printf("wifi: no bridge on mdns (%d found)\n", n);
}

static void poll_failed(const String &why)
{
  Serial.printf("wifi poll failed: %s\n", why.c_str());
  if (bridge_urls.size() > 1) url_at = (url_at + 1) % bridge_urls.size();  // the Mac may have another address here
  if (++fails_in_row >= FAILS_TO_REPORT) set_status(false, why);
  if (fails_in_row == FAILS_TO_REPORT) find_bridge();  // the Mac may have a new address: ask the network once
  // Still nothing on this network: the Mac is elsewhere. With a tunnel known, go remote (BLE is not coming back here).
  if (fails_in_row == FAILS_TO_REPORT * 2 && !remote_on && WiFi.status() == WL_CONNECTED && wifi_store_remote().length()) {
    remote_auto = true;
    wifi_remote_request();
  }
}

// The Wi-Fi app's requests (LVGL task → this task, which alone drives the radio): a scan, or a trial join with a typed
// password. The trial disconnects a fallback link for a few seconds and rejoins it after.
static SemaphoreHandle_t req_mux;
static bool scan_wanted = false, try_wanted = false;
static std::vector<WifiScanItem> scan_items;
static uint32_t scan_version = 0;
static String try_ssid, try_pass, try_why;
static int try_state = 0;  // 0 idle / pending, 1 joined, -1 failed

void wifi_request_scan()
{
  xSemaphoreTake(req_mux, portMAX_DELAY);
  scan_wanted = true;
  xSemaphoreGive(req_mux);
}

uint32_t wifi_scan_take(std::vector<WifiScanItem> &out)
{
  xSemaphoreTake(req_mux, portMAX_DELAY);
  out = scan_items;
  uint32_t v = scan_version;
  xSemaphoreGive(req_mux);
  return v;
}

void wifi_request_try(const String &ssid_in, const String &pass_in)
{
  xSemaphoreTake(req_mux, portMAX_DELAY);
  try_ssid = ssid_in;
  try_pass = pass_in;
  try_state = 0;
  try_why = "";
  try_wanted = true;
  xSemaphoreGive(req_mux);
}

int wifi_try_result(String &why)
{
  xSemaphoreTake(req_mux, portMAX_DELAY);
  int s = try_wanted ? 0 : try_state;
  why = try_why;
  xSemaphoreGive(req_mux);
  return s;
}

static void serve_requests()
{
  xSemaphoreTake(req_mux, portMAX_DELAY);
  bool scan = scan_wanted, trial = try_wanted;
  String s = try_ssid, p = try_pass;
  xSemaphoreGive(req_mux);
  if (!scan && !trial) return;
  bool was_on = radio_on;
  if (!was_on) WiFi.mode(WIFI_STA);
  if (scan) {
    int n = WiFi.scanNetworks();
    std::vector<WifiScanItem> items;
    for (int i = 0; i < n; i++) {
      String name = WiFi.SSID(i);
      if (!name.length()) continue;  // hidden networks
      bool merged = false;
      for (WifiScanItem &it : items) {
        if (it.ssid == name) it.rssi = max(it.rssi, (int)WiFi.RSSI(i)), merged = true;
      }
      if (!merged) items.push_back({name, (int)WiFi.RSSI(i), WiFi.encryptionType(i) == WIFI_AUTH_OPEN});
    }
    WiFi.scanDelete();
    std::sort(items.begin(), items.end(), [](const WifiScanItem &a, const WifiScanItem &b) { return a.rssi > b.rssi; });
    xSemaphoreTake(req_mux, portMAX_DELAY);
    scan_items = items;
    scan_version++;
    scan_wanted = false;
    xSemaphoreGive(req_mux);
  }
  if (trial) {
    WiFi.disconnect();
    vTaskDelay(pdMS_TO_TICKS(200));
    wifi_reason = 0;
    WiFi.begin(s.c_str(), p.c_str());
    uint32_t start = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - start < 15000) {
      int r = wifi_reason;
      if (r == WIFI_REASON_AUTH_FAIL || r == WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT || r == WIFI_REASON_HANDSHAKE_TIMEOUT) break;
      vTaskDelay(pdMS_TO_TICKS(200));
    }
    bool ok = WiFi.status() == WL_CONNECTED;
    int r = wifi_reason;
    String why = ok ? "" : r == WIFI_REASON_NO_AP_FOUND ? "not found on 2.4 GHz"
                 : r == WIFI_REASON_AUTH_FAIL || r == WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT || r == WIFI_REASON_HANDSHAKE_TIMEOUT ? "wrong password?"
                 : r ? "refused (reason " + String(r) + ")" : "no answer from the network";
    Serial.printf("wifi trial %s: %s\n", s.c_str(), ok ? "joined" : why.c_str());  // the SSID only
    WiFi.disconnect();
    vTaskDelay(pdMS_TO_TICKS(200));
    wifi_reason = 0;
    if (was_on) WiFi.begin(ssid.c_str(), pass.c_str());  // the fallback link, back on its own network
    xSemaphoreTake(req_mux, portMAX_DELAY);
    try_state = ok ? 1 : -1;
    try_why = why;
    try_wanted = false;
    xSemaphoreGive(req_mux);
  }
  if (!was_on) WiFi.mode(WIFI_OFF);
}

static String wifi_problem()
{
  if (ever_joined && wifi_reason) return L("wifi: weak signal (", "wifi: слабкий сигнал (") + String(last_rssi) + L(" dBm) · rejoining", " dBm) · перепідключаюсь");
  switch (wifi_reason) {
    case 0: return "wifi…";
    case WIFI_REASON_NO_AP_FOUND: return L("wifi: network not found on 2.4 GHz", "wifi: мережу 2.4 ГГц не знайдено");
    case WIFI_REASON_AUTH_FAIL:
    case WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT:
    case WIFI_REASON_HANDSHAKE_TIMEOUT: return L("wifi: wrong password?", "wifi: хибний пароль?");
    default: return L("wifi: reason ", "wifi: помилка ") + String(wifi_reason);
  }
}

// For the OTA's failure line: joined (then the bridge did not answer) or the stack's last disconnect reason. No SSID.
static int air_count = 0, known_count = 0, picked_rssi = -1000;  // the last pick_network() scan, for wifi_join_state()

String wifi_join_state()
{
  String air = " (" + String(air_count) + " on the air, " + String(known_count) + " known" +
               (picked_rssi > -1000 ? ", best " + String(picked_rssi) + " dBm" : ", none in reach") + ")";
  if (WiFi.status() == WL_CONNECTED)
    return "joined " + ssid + " at " + String(WiFi.RSSI()) + " dBm, ch " + String(WiFi.channel()) + ", ip " + WiFi.localIP().toString() +
           ", the bridge did not answer";
  if (!wifi_reason) return "no join yet" + air;
  if (wifi_reason == WIFI_REASON_NO_AP_FOUND) return "network not found on 2.4 GHz" + air;
  return "reason " + String(wifi_reason) + (wifi_reason == WIFI_REASON_AUTH_FAIL || wifi_reason == WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT ||
                                                    wifi_reason == WIFI_REASON_HANDSHAKE_TIMEOUT ? " (password?)" : "");
}

// The strongest network on the air that the store knows (by name or by its 2.4 GHz twin); none seen: the first stored.
// The home network (where the bridge answered on the LAN) counts HOME_BONUS_DB stronger: back home with the phone's
// hotspot in a pocket, the knob must join home, or remote mode would start again on the hotspot.
#define HOME_BONUS_DB 15
static void pick_network()
{
  std::vector<WifiNet> known = wifi_store_list();
  String home = wifi_store_home();
  int n = WiFi.scanNetworks(), best_rssi = -1000, best_score = -1000;
  ssid = known.empty() ? "" : known[0].ssid;
  pass = known.empty() ? "" : known[0].pass;
  for (int i = 0; i < n; i++) {
    for (const WifiNet &k : known) {
      String twin = wifi_band_twin(k.ssid);
      int score = WiFi.RSSI(i) + (home.length() && WiFi.SSID(i) == home ? HOME_BONUS_DB : 0);
      if ((WiFi.SSID(i) == k.ssid || (twin.length() && WiFi.SSID(i) == twin)) && score > best_score) {
        best_score = score;
        best_rssi = WiFi.RSSI(i);
        ssid = WiFi.SSID(i);
        pass = k.pass;
      }
    }
  }
  WiFi.scanDelete();
  air_count = max(0, n), known_count = known.size(), picked_rssi = best_rssi;
  Serial.printf("wifi: %d on the air, %d known, joining %s (%d dBm)\n", n, (int)known.size(), ssid.c_str(), best_rssi);
}

// Every request is signed with the knob's own key (device_key.cpp): no bridge token in this firmware. False while the
// clock is unset. The answer's signature header is collected for device_answer_ok().
static const char *ANSWER_HEADERS[] = {"X-Clawd-Sig"};
static bool open_request(HTTPClient &http, const char *method, const String &path, const String &body, int timeout, String &nonce)
{
  http.setTimeout(timeout);
  if (remote_on) {
    http.useHTTP10(false);  // HTTP/1.1: the TLS session stays open between requests
    http.begin(*tls_client, remote_base + path);
  } else {
    http.useHTTP10(true);  // no chunked encoding: the body length is known up front
    http.begin((bridge_urls.empty() ? String(BRIDGE_URL) : bridge_urls[url_at % bridge_urls.size()]) + path);
  }
  http.collectHeaders(ANSWER_HEADERS, 1);
  return device_sign(http, method, path, body, nonce);
}

// A broken remote session: drop the socket so the next request makes a fresh handshake.
static void remote_reset()
{
  if (remote_on && tls_client) tls_client->stop();
}

// A 401 means the bridge does not know this knob's key (not enrolled yet, or revoked): BLE enrols it again.
static String refused(int code)
{
  if (code == 401) return L("bridge: key not accepted · connect BLE", "бридж: ключ не прийнято · підключи BLE");
  return code > 0 ? "bridge HTTP " + String(code) : "bridge offline (" + String(code) + ")";
}

// Reads a whole body: parsing straight from the socket gave up on a slow, lossy link. The answer must carry the
// bridge's signature over this request's nonce: an mDNS look-alike cannot make one.
static bool get_body(const String &path, String &body, String &why)
{
  HTTPClient local;
  HTTPClient &http = remote_on ? remote_http() : local;
  String nonce;
  if (!open_request(http, "GET", path, "", 5000, nonce)) {
    http.end();
    why = L("waiting for the clock", "чекаю годинник");
    return false;
  }
  int code = http.GET();
  if (code != 200) {
    http.end();
    if (code < 0) remote_reset();
    why = refused(code);
    return false;
  }
  int expected = http.getSize();
  body = http.getString();
  String sig = http.header("X-Clawd-Sig");
  http.end();
  if (expected > 0 && (int)body.length() != expected) {
    why = "bridge: body cut short";
    return false;
  }
  if (!device_answer_ok(nonce, body, sig)) {
    why = L("bridge: answer not signed — not our Mac?", "бридж: відповідь без підпису — не наш Мак?");
    if (bridge_urls.size() > 1) url_at = (url_at + 1) % bridge_urls.size();
    return false;
  }
  return true;
}

// HTTPClient codes that mean the request never reached the bridge, so sending it again cannot repeat it.
// -5 / -11 may come after the bridge acted: not retried, or a double tap could press Enter twice.
static bool undelivered(int code)
{
  return code == HTTPC_ERROR_CONNECTION_REFUSED || code == HTTPC_ERROR_SEND_HEADER_FAILED ||
         code == HTTPC_ERROR_SEND_PAYLOAD_FAILED || code == HTTPC_ERROR_NOT_CONNECTED;
}

static bool send_command(const Command &c)
{
  HTTPClient local;
  HTTPClient &http = remote_on ? remote_http() : local;
  String nonce;
  if (!open_request(http, "POST", "/api/cmd", c.body, 3000, nonce)) {
    http.end();
    return false;  // no clock yet: kept for a retry, nothing went out
  }
  http.addHeader("Content-Type", "application/json");
  int code = http.POST(c.body);
  String note;
  bool ok = false;
  if (code == 200) {
    String answer = http.getString();
    JsonDocument ack;
    if (!device_answer_ok(nonce, answer, http.header("X-Clawd-Sig"))) note = L("answer not signed", "відповідь без підпису");
    else if (!deserializeJson(ack, answer)) {
      ok = ack["ok"] | false;
      note = ack["note"] | "";
    }
  } else if (code == 401) {
    note = L("key not accepted", "ключ не прийнято");
  }
  http.end();
  if (code < 0) remote_reset();
  if (undelivered(code)) return false;
  set_status(code == 200, ok ? c.kind + L(" ok", " ок") : c.kind + L(" failed", " не вдалось") + (code != 200 ? " HTTP " + String(code) : "") +
                              (note.length() ? ": " + note : ""));
  return true;
}

static void retry_later(const Command &c)
{
  if (millis() - c.queued_at > RETRY_FOR_MS) {
    set_status(false, c.kind + L(" dropped: bridge unreachable", " скасовано: бридж недоступний"));
    return;
  }
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  bool superseded = false;
  for (const Command &queued : shared.commands) superseded |= c.kind == "go" && queued.kind == "go";
  if (!superseded) shared.commands.push_front(c);
  xSemaphoreGive(shared_mux);
}

static void radio(bool on)
{
  if (on == radio_on) return;
  radio_on = on;
  if (on) {
    Serial.println("wifi: fallback on");
    WiFi.mode(WIFI_STA);
    WiFi.setSleep(false);  // modem power-save drops the link on a weak 2.4 GHz signal
    WiFi.setAutoReconnect(true);
    pick_network();
    bridge_urls = wifi_store_urls();
    url_at = 0;
    WiFi.begin(ssid.c_str(), pass.c_str());
  } else {
    Serial.println("wifi: off");
    if (mdns_on) MDNS.end(), mdns_on = false;
    WiFi.disconnect(true);
    WiFi.mode(WIFI_OFF);
    xSemaphoreTake(shared_mux, portMAX_DELAY);
    if (shared.link == LINK_WIFI) shared.link = LINK_NONE;
    xSemaphoreGive(shared_mux);
  }
}

// A remote dictation (.work/plans/knob-remote.md phase 3): the mic task's V lines are collected here as ADPCM in PSRAM, and
// after its end the Wi-Fi task uploads the whole recording (signed POST /api/voice), then polls GET /api/voice?id= for the
// text, which goes where the relay's X line goes. The text is never printed.
#define VOICE_MAX (64 * 8000 + 1024)  // a dictation stops at 60 s; ADPCM is 8 KB a second
static uint8_t *voice_buf = nullptr;
static volatile size_t voice_len = 0;
enum { VOICE_IDLE, VOICE_RECORDING, VOICE_READY };
static volatile int voice_state = VOICE_IDLE;

void wifi_voice_line(const String &line)  // the mic task
{
  if (line.startsWith("V {")) {
    if (line.indexOf("\"start\"") > 0) {
      if (!voice_buf) voice_buf = (uint8_t *)ps_malloc(VOICE_MAX);
      voice_len = 0;
      voice_state = voice_buf ? VOICE_RECORDING : VOICE_IDLE;
    } else if (line.indexOf("\"end\"") > 0 && voice_state == VOICE_RECORDING) {
      voice_state = VOICE_READY;
    } else {
      voice_state = VOICE_IDLE;  // cancelled
    }
    return;
  }
  if (voice_state != VOICE_RECORDING || line.length() < 3) return;
  size_t out = 0;
  if (voice_len + line.length() >= VOICE_MAX) return;
  mbedtls_base64_decode(voice_buf + voice_len, VOICE_MAX - voice_len, &out, (const uint8_t *)line.c_str() + 2, line.length() - 2);
  voice_len += out;
}

static void upload_voice()  // the Wi-Fi task
{
  voice_state = VOICE_IDLE;
  size_t len = voice_len;
  uint32_t started = millis();
  HTTPClient &http = remote_http();
  http.setTimeout(20000);
  http.useHTTP10(false);
  http.begin(*tls_client, remote_base + "/api/voice");
  http.collectHeaders(ANSWER_HEADERS, 1);
  String nonce, id;
  if (!device_sign_bytes(http, "POST", "/api/voice", voice_buf, len, nonce)) {
    http.end();
    link_transcript("", L("no clock yet", "немає годинника"));
    return;
  }
  http.addHeader("Content-Type", "application/octet-stream");
  int code = http.POST(voice_buf, len);
  String answer = code > 0 ? http.getString() : "";
  bool signed_ok = device_answer_ok(nonce, answer, http.header("X-Clawd-Sig"));
  http.end();
  if (code < 0) remote_reset();
  JsonDocument doc;
  if (code == 202 && signed_ok && !deserializeJson(doc, answer)) id = doc["id"] | "";
  if (!id.length()) {
    link_transcript("", code == 202 ? L("answer not signed", "відповідь без підпису") : refused(code));
    return;
  }
  Serial.printf("voice: %u bytes up in %u ms, id %s\n", (unsigned)len, (unsigned)(millis() - started), id.c_str());
  for (int i = 0; i < 45; i++) {  // the transcription takes 1–4 s
    vTaskDelay(pdMS_TO_TICKS(800));
    String body, why;
    if (!get_body("/api/voice?id=" + id, body, why)) continue;
    JsonDocument v;
    if (deserializeJson(v, body) || (v["pending"] | false)) continue;
    Serial.printf("voice: %s in %u ms\n", v["error"].is<const char *>() ? "error" : "text", (unsigned)(millis() - started));
    link_transcript(v["text"] | "", v["error"] | "");
    return;
  }
  link_transcript("", L("transcription timed out", "розшифровка не встигла"));
}

// Tests only (.work/plans/knob-remote.md phase 0): `T tls <https base>` releases BLE, joins Wi-Fi and makes one signed HTTPS
// request with the built-in CA bundle, sampling internal RAM every 2 ms — the peak cost of TLS next to LVGL. Then restarts
// (BLE comes back only with a reboot). The URL is never printed.
static volatile int tls_state = 0;  // 0 none · 1 wanted · 2 done
static String tls_base;
static bool tls_mic = false;  // "T tls <base> mic": also the mic and a 32 KB upload on the open session
static volatile uint32_t tls_min_internal, tls_min_dma;
static volatile bool tls_sampling = false;

void wifi_tls_test(const String &arg)  // LVGL task
{
  int space = arg.indexOf(' ');
  tls_base = space < 0 ? arg : arg.substring(0, space);
  tls_mic = space >= 0 && arg.substring(space + 1) == "mic";
  ble_release();
  tls_state = 1;
}

static void tls_sampler(void *)
{
  while (tls_sampling) {
    uint32_t free_now = heap_caps_get_free_size(MALLOC_CAP_INTERNAL), dma = heap_caps_get_largest_free_block(MALLOC_CAP_DMA);
    if (free_now < tls_min_internal) tls_min_internal = free_now;
    if (dma < tls_min_dma) tls_min_dma = dma;
    vTaskDelay(pdMS_TO_TICKS(2));
  }
  vTaskDelete(NULL);
}

static void run_tls_test()
{
  uint32_t before = heap_caps_get_free_size(MALLOC_CAP_INTERNAL), before_dma = heap_caps_get_largest_free_block(MALLOC_CAP_DMA);
  tls_min_internal = before, tls_min_dma = before_dma, tls_sampling = true;
  xTaskCreatePinnedToCoreWithCaps(tls_sampler, "tlsprobe", 4096, NULL, 2, NULL, 1, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
  uint32_t t0 = millis();
  int code;
  bool signed_ok = false;
  int mic_bytes = 0, post_code = 0;
  uint32_t min_after_get = 0;
  {
    NetworkClientSecure client;
    client.useBuiltinCACertBundle();
    HTTPClient http;
    http.setReuse(true);  // HTTP/1.1 keep-alive: the TLS session stays open between requests (phase 2 needs it)
    http.setTimeout(15000);
    http.begin(client, tls_base + "/api/ping");
    http.collectHeaders(ANSWER_HEADERS, 1);
    String nonce;
    device_sign(http, "GET", "/api/ping", "", nonce);
    code = http.GET();
    if (code == 200) {
      String body = http.getString();
      signed_ok = device_answer_ok(nonce, body, http.header("X-Clawd-Sig"));
    }
    min_after_get = tls_min_internal;
    if (tls_mic) {
      // The worst case of a remote dictation: the session still open, the mic recording, then the upload on it.
      mic_bytes = mic_probe(2000);
      String upload;
      upload.reserve(32768);
      for (int i = 0; i < 32768; i++) upload += (char)('a' + i % 26);
      http.begin(client, tls_base + "/api/ping");
      http.collectHeaders(ANSWER_HEADERS, 1);
      device_sign(http, "POST", "/api/ping", upload, nonce);
      post_code = http.POST(upload);
      http.getString();
    }
    http.end();
  }
  uint32_t ms = millis() - t0;
  tls_sampling = false;
  vTaskDelay(pdMS_TO_TICKS(20));
  uint32_t after = heap_caps_get_free_size(MALLOC_CAP_INTERNAL);
  if (tls_mic) Serial.printf("tls test: mic %d bytes (%s) with the session open · upload 32 KB → HTTP %d · min after the GET %u\n", mic_bytes,
                            mic_bytes < 0 ? "NO DMA" : "ok", post_code, (unsigned)min_after_get);
  Serial.printf("tls test: HTTP %d · answer %s · %u ms · internal before %u, min %u (peak cost %u), after %u · dma largest before %u, min %u\n",
                code, signed_ok ? "signed" : "NOT signed", (unsigned)ms, (unsigned)before, (unsigned)tls_min_internal,
                (unsigned)(before - tls_min_internal), (unsigned)after, (unsigned)before_dma, (unsigned)tls_min_dma);
  tls_state = 2;
  delay(3000);
  ESP.restart();
}

static void wifi_task(void *)
{
  WiFi.onEvent([](arduino_event_id_t, arduino_event_info_t info) {
    int reason = info.wifi_sta_disconnected.reason;
    if (reason != WIFI_REASON_STA_LEAVING && reason != WIFI_REASON_ASSOC_LEAVE) wifi_reason = reason;
  }, ARDUINO_EVENT_WIFI_STA_DISCONNECTED);
  uint32_t relay_last = millis(), last_poll = 0, last_detail = 0, lost_at = 0;
  bool joined = false, linked_once = false;
  for (;;) {
    serve_requests();
    bool relay = link_alive(LINK_BLE) || link_alive(LINK_USB);
    if (relay) relay_last = millis();
    // A live Bluetooth connection keeps Wi-Fi off even while the relay is quiet: both share one radio, and a Wi-Fi
    // join next to a waking Mac's BLE link dropped it every 2-3 s (2026-12-09). The relay holds that connection, so a
    // dead relay drops it too, and then the fallback starts as before.
    if (ble_connected()) relay_last = millis();
    if (relay || ble_connected()) linked_once = true;
    uint32_t after = linked_once ? FALLBACK_AFTER_MS : BOOT_FALLBACK_MS;
    bool wanted = settings.wifi && !wifi_store_list().empty() && !relay && millis() - relay_last > after;
    if (tls_state == 1) wanted = true;  // tests: the TLS probe (BLE released)
    if (remote_on || remote_wanted) wanted = true;  // remote mode: BLE is gone, Wi-Fi is the only link
    if (ota_wanted()) wanted = true;  // an OTA offer: Wi-Fi now, BLE has been released for it (ota.cpp)
    radio(wanted);
    if (!wanted) {
      joined = false;
      // Wi-Fi off is the user's choice, not the problem: the missing link is Bluetooth (user, 2026-11-14: «вимкнений
      // Wi-Fi, а ти показуєш … Wi-Fi off»).
      // A BLE drop reconnects in ~3 s (the Mac's radio is busy with HID and A2DP): only a link gone longer than
      // LINK_GRACE_MS is a problem to show (user, 2026-12-23: «дуже часто вивалюється … чекаю на релей»).
      if (!relay && !link_recent(LINK_BLE) && !link_recent(LINK_USB)) set_status(false, ble_connected() ? L("waiting for the relay…", "чекаю на релей…") : L("Bluetooth: looking for the Mac…", "Bluetooth: шукаю Мак…"));
      vTaskDelay(pdMS_TO_TICKS(250));
      continue;
    }
    if (WiFi.status() != WL_CONNECTED) {
      drop_stale_commands();
      if (!lost_at) lost_at = millis();
      // The stack's own reconnect can stall; restarting sooner than 20 s collides with its attempt.
      if (millis() - lost_at > 20000) {
        WiFi.disconnect();
        vTaskDelay(pdMS_TO_TICKS(200));
        pick_network();  // maybe another known network is in reach now
        WiFi.begin(ssid.c_str(), pass.c_str());
        lost_at = millis();
      }
      set_status(false, wifi_problem() + " · " + ssid);
      joined = false;
      vTaskDelay(pdMS_TO_TICKS(500));
      continue;
    }
    lost_at = 0;
    last_rssi = WiFi.RSSI();
    if (!joined) {
      joined = ever_joined = true;
      wifi_reason = 0;
      configTime(0, 0, "pool.ntp.org", "time.apple.com");
      xSemaphoreTake(shared_mux, portMAX_DELAY);
      shared.link = LINK_WIFI;
      xSemaphoreGive(shared_mux);
      find_bridge();
    }
    if (tls_state == 1) {
      run_tls_test();
      continue;
    }
    if (ota_wanted()) {
      // Every address the Mac has here, the last good one first: one stale address must not fail the whole update.
      std::vector<String> urls;
      for (size_t k = 0; k < bridge_urls.size(); k++) urls.push_back(bridge_urls[(url_at + k) % bridge_urls.size()]);
      if (urls.empty()) urls.push_back(String(BRIDGE_URL));
      ota_download(urls);
      continue;  // a failed download comes back here with the offer cleared: the fallback rules again
    }
    if (remote_on && voice_state == VOICE_READY) {
      upload_voice();
      continue;
    }
    uint32_t poll_ms = remote_on ? REMOTE_POLL_MS : POLL_MS;  // the tunnel is slower; the battery lasts longer
    static uint32_t home_checked = 0;
    if (remote_on && !home_checked) home_checked = millis();
    // Only a remote mode the fallback chose ends by itself; one the user chose stays until the Settings row restarts it.
    if (remote_on && remote_auto && millis() - home_checked > HOME_CHECK_MS) {
      home_checked = millis();
      bool bridge_here = home_bridge_seen();
      if (bridge_here || home_network_heard()) {  // back home: a restart brings BLE and the LAN back
        Serial.println(bridge_here ? "remote: the home bridge is on this network · restarting for BLE"
                                   : "remote: the home network is on the air · restarting for BLE");
        delay(200);
        ESP.restart();
      }
    }
    Command c;
    if (pop_command(c)) {
      if (send_command(c)) last_poll = millis() - poll_ms + 250;  // show where Orca went soon after
      else retry_later(c);
      continue;
    }
    String body, why;
    if (millis() - last_poll >= poll_ms) {
      last_poll = millis();
      if (!get_body("/api/state", body, why)) poll_failed(why);
      else if (apply_state(body, (remote_on ? L("remote · ", "віддалено · ") : String("wifi ")) + String(last_rssi) + " dBm")) {
        fails_in_row = 0;
        if (!remote_on) wifi_store_set_home(WiFi.SSID());  // the bridge answered on the LAN: this network is home
      }
      else poll_failed("bad json");
    }
    xSemaphoreTake(shared_mux, portMAX_DELAY);
    String want = shared.want_detail;
    xSemaphoreGive(shared_mux);
    if (want.length() && millis() - last_detail >= poll_ms) {
      last_detail = millis();
      String path = "/api/agent?id=" + want;
      path.replace("%", "%25");
      path.replace(" ", "%20");
      if (get_body(path, body, why)) apply_detail(body);
    }
    vTaskDelay(pdMS_TO_TICKS(20));
  }
}

void wifi_link_start()
{
  req_mux = xSemaphoreCreateMutex();
  WiFi.mode(WIFI_OFF);
  xTaskCreatePinnedToCoreWithCaps(wifi_task, "wifi", 16 * 1024, NULL, 1, NULL, 0, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
}
