// OTA: a new build over Wi-Fi from the bridge, with no USB cable (.work/plans/knob-ota.md; user, 2026-12-23).
//   `build.sh ota` stages the .bin on the Mac → the relay sends `U {"size","md5"}` over BLE → the knob drops BLE (the
//   radio is shared: a Wi-Fi join next to a live BLE link dropped it every 2–3 s), joins a stored network, streams
//   GET /api/firmware (bearer) into PSRAM; the LVGL task writes it to the free OTA slot, checks the MD5, restarts.
// No stored network → refused at once over BLE ("update over USB"): nothing is dropped or written.
// Rollback: verifyRollbackLater() keeps a new image "pending"; it is marked valid only after a link has been up for
// 30 s. A build that crashes or never links before that → the bootloader boots the previous one.
#include "deck.h"
#include <WiFi.h>
#include <HTTPClient.h>
#include <Update.h>
#include <esp_ota_ops.h>
#include "secrets.h"

#define VALID_AFTER_MS 30000
#define JOIN_WITHIN_MS 60000  // no Wi-Fi join (or no first byte) by then: give up, BLE back

static volatile bool wanted = false;  // an offer is being carried out (the Wi-Fi task downloads, the LVGL task writes)
static volatile int progress = -1;    // 0–100 while downloading, -1 idle
static uint32_t offer_size = 0, offered_at = 0;
static String offer_md5, result;      // result: what to tell the Mac once a link is back ("L ota …")
static lv_obj_t *layer, *arc, *label, *hint;

extern "C" bool verifyRollbackLater() { return true; }  // Arduino: do not mark a new app valid at start; we do

// The radio is Wi-Fi's only once the LVGL task has released BLE (ble_release, ota_tick).
static volatile bool ble_freed = false;
static uint32_t restart_at = 0;  // a failed OTA after BLE was released: restart to get it back
// A failure's line survives that restart in RTC memory and goes to the Mac after the boot.
RTC_NOINIT_ATTR static uint32_t rtc_ota_magic;
RTC_NOINIT_ATTR static char rtc_ota_note[200];  // room for the Wi-Fi state (network, dBm, ip)
#define OTA_NOTE_MAGIC 0x4F544131
bool ota_wanted() { return wanted && ble_freed; }

// The relay's U line (BLE / USB task).
void ota_offer(const String &body, LinkKind via)
{
  JsonDocument doc;
  if (deserializeJson(doc, body) || !doc["size"].is<uint32_t>() || !doc["md5"].is<const char *>()) {
    Serial.println("ota: bad offer");
    return;
  }
  if (wanted) return;
  if (wifi_store_list().empty()) {  // the user's choice (2026-12-23): no Wi-Fi → refuse, the update goes over USB
    String why = "L ota refused: no Wi-Fi network stored — update over USB";
    if (via == LINK_BLE) ble_send_line(why);
    Serial.println(why);
    return;
  }
  offer_size = doc["size"];
  offer_md5 = (const char *)doc["md5"];
  result = "";
  progress = 0;
  offered_at = millis();
  wanted = true;
  Serial.printf("ota: offer %u bytes, md5 %s — dropping BLE for Wi-Fi\n", offer_size, offer_md5.c_str());
  // The LVGL task releases BLE on its next tick (never from this, the BLE line task): the radio and its RAM go to Wi-Fi.
}

static void finish(const String &why)
{
  result = why;
  Serial.println(why.substring(2));
  progress = -1;
  wanted = false;
  if (!ble_freed) return;
  strncpy(rtc_ota_note, why.c_str(), sizeof(rtc_ota_note) - 1);
  rtc_ota_note[sizeof(rtc_ota_note) - 1] = 0;
  rtc_ota_magic = OTA_NOTE_MAGIC;
  restart_at = millis() + 1500;  // BLE comes back only with a reboot; the line is told after it
}

// Flash writes only from the LVGL task (its stack is internal RAM): a flash write from the Wi-Fi task, whose stack is
// in PSRAM, asserted in cache_utils.c — the first OTA crashed there (2026-12-23, found by the crash reporter), and an
// internal-stack download task found no room next to Wi-Fi. So the Wi-Fi task fetches the whole image into PSRAM
// (progress 0–50), and the LVGL task writes it to the free slot in 16 KB steps (50–100) and restarts.
static uint8_t *image = nullptr;      // PSRAM, offer_size bytes
static volatile bool image_ready = false;
static size_t written = 0;
#define WRITE_STEP (16 * 1024)

// The Wi-Fi task, once joined (~30 s for 2 MB). Blocks that task while it runs.
void ota_download(const std::vector<String> &urls)
{
  HTTPClient http;
  int code = 0;
  String codes;  // one code per address tried, for the failure line
  for (const String &base_url : urls) {
    http.useHTTP10(true);
    http.setTimeout(15000);
    http.begin(base_url + "/api/firmware");
    String nonce;  // signed like every request (device_key.cpp); the image itself is checked by the md5 from the BLE offer
    device_sign(http, "GET", "/api/firmware", "", nonce);
    code = http.GET();
    if (code == 200) break;
    http.end();
    codes += (codes.length() ? "," : "") + String(code);
  }
  if (code != 200)
    return finish("L ota failed: bridge HTTP " + codes + " at " + String((int)urls.size()) + " address" + (urls.size() == 1 ? "" : "es") +
                  " · " + wifi_join_state());
  int size = http.getSize();
  if (size != (int)offer_size) {
    http.end();
    return finish("L ota failed: size " + String(size) + " ≠ offered " + String(offer_size));
  }
  if (!image) image = (uint8_t *)ps_malloc(size);
  if (!image) {
    http.end();
    return finish("L ota failed: no PSRAM for " + String(size) + " bytes");
  }
  WiFiClient *stream = http.getStreamPtr();
  int done = 0;
  uint32_t last_byte = millis();
  while (done < size) {
    int avail = stream->available();
    if (!avail) {
      if (!http.connected() || millis() - last_byte > 15000) break;
      vTaskDelay(pdMS_TO_TICKS(5));
      continue;
    }
    int n = stream->readBytes(image + done, min(avail, size - done));
    if (n <= 0) break;
    done += n;
    last_byte = millis();
    progress = max(1, (int)(50LL * done / size));
  }
  http.end();
  if (done < size) return finish("L ota failed: got " + String(done) + " of " + String(size) + " bytes");
  written = 0;
  image_ready = true;  // the LVGL task takes it from here
  while (wanted) vTaskDelay(pdMS_TO_TICKS(100));  // keep Wi-Fi quiet until the write ends (restart or failure)
}

// LVGL task: one step of the flash write; the last step checks the MD5 and restarts.
static void write_step()
{
  if (written == 0 && (!Update.begin(offer_size, U_FLASH) || !Update.setMD5(offer_md5.c_str()))) {
    image_ready = false;
    return finish(String("L ota failed: ") + Update.errorString());
  }
  size_t n = min((size_t)WRITE_STEP, (size_t)offer_size - written);
  if (Update.write(image + written, n) != n) {
    Update.abort();
    image_ready = false;
    return finish(String("L ota failed: write at ") + String(written) + " (" + Update.errorString() + ")");
  }
  written += n;
  progress = 50 + (int)(50LL * written / offer_size);
  if (written < offer_size) return;
  image_ready = false;
  if (!Update.end(true)) return finish(String("L ota failed: ") + Update.errorString());  // the MD5 is checked here
  Serial.println("ota: written, restarting into the new build");
  delay(300);
  ESP.restart();
}

// The link task: the result line once a link is up again ("L ota failed: …").
String ota_take_result()
{
  if (rtc_ota_magic == OTA_NOTE_MAGIC) {  // a failed OTA restarted the knob to get BLE back
    rtc_ota_magic = 0;
    rtc_ota_note[sizeof(rtc_ota_note) - 1] = 0;
    return String(rtc_ota_note);
  }
  String r = result;
  result = "";
  return r;
}

// LVGL task: the progress screen while it runs; marks a new image valid once a link has lasted 30 s.
void ota_tick(uint32_t now)
{
  if (wanted && !ble_freed) {
    ble_release();
    ble_freed = true;
  }
  if (restart_at && (int32_t)(now - restart_at) >= 0) {
    Serial.println("ota: restarting to bring BLE back");
    delay(100);
    ESP.restart();
  }
  static uint32_t linked_since = 0;
  static bool settled = false;
  if (!settled) {
    bool linked = link_alive(LINK_BLE) || link_alive(LINK_USB) || link_alive(LINK_WIFI);
    if (!linked) linked_since = 0;
    else if (!linked_since) linked_since = now ? now : 1;
    if (linked_since && now - linked_since >= VALID_AFTER_MS) {
      settled = true;
      esp_ota_img_states_t state;
      if (esp_ota_get_state_partition(esp_ota_get_running_partition(), &state) == ESP_OK && state == ESP_OTA_IMG_PENDING_VERIFY) {
        esp_ota_mark_app_valid_cancel_rollback();
        Serial.println("ota: the new build is marked valid");
      }
    }
  }
  if (wanted && progress == 0 && now - offered_at > JOIN_WITHIN_MS) finish("L ota failed: no Wi-Fi join in 60 s · " + wifi_join_state());
  if (image_ready) write_step();
  if (!layer) return;
  int p = progress;
  if (p < 0) {
    if (!lv_obj_has_flag(layer, LV_OBJ_FLAG_HIDDEN)) lv_obj_add_flag(layer, LV_OBJ_FLAG_HIDDEN);
    return;
  }
  if (lv_obj_has_flag(layer, LV_OBJ_FLAG_HIDDEN)) lv_obj_clear_flag(layer, LV_OBJ_FLAG_HIDDEN);
  static int shown = -2;
  if (p == shown) return;
  shown = p;
  lv_arc_set_value(arc, p);
  set_text(label, p == 0 ? "…" : String(p) + "%");
  // The phase, so the number reads as something (wayfinding): fetching (0–50) is safe to lose, writing is not.
  set_text(hint, p < 50 ? L("downloading over Wi-Fi", "завантаження по Wi-Fi") : L("writing · do not switch off", "запис · не вимикай"));
}

void ota_create()
{
  layer = lv_obj_create(lv_layer_top());
  lv_obj_set_size(layer, 360, 360);
  lv_obj_center(layer);
  lv_obj_set_style_bg_color(layer, lv_color_hex(C_BG), 0);
  lv_obj_set_style_bg_opa(layer, LV_OPA_COVER, 0);
  lv_obj_set_style_border_width(layer, 0, 0);
  lv_obj_set_style_radius(layer, 0, 0);
  lv_obj_clear_flag(layer, LV_OBJ_FLAG_SCROLLABLE);
  arc = lv_arc_create(layer);
  lv_obj_set_size(arc, 300, 300);
  lv_obj_center(arc);
  lv_arc_set_rotation(arc, 270);
  lv_arc_set_bg_angles(arc, 0, 360);
  lv_arc_set_range(arc, 0, 100);
  lv_obj_remove_style(arc, NULL, LV_PART_KNOB);
  lv_obj_clear_flag(arc, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_style_arc_width(arc, 8, LV_PART_MAIN);
  lv_obj_set_style_arc_color(arc, lv_color_hex(0x17181C), LV_PART_MAIN);
  lv_obj_set_style_arc_width(arc, 8, LV_PART_INDICATOR);
  lv_obj_set_style_arc_color(arc, lv_color_hex(C_WORKING), LV_PART_INDICATOR);
  lv_obj_set_style_arc_rounded(arc, true, LV_PART_INDICATOR);
  label = make_label(layer, &deck_bold_30, C_INK, 0, 240);
  lv_obj_align(label, LV_ALIGN_CENTER, 0, 0);
  hint = make_label(layer, &deck_14, C_MUTED, 0, 240);
  lv_obj_align(hint, LV_ALIGN_CENTER, 0, 40);
  lv_obj_t *title = make_label(layer, &deck_bold_16, C_WORKING, 0, 300);  // where am I: the update, not a stuck page
  lv_obj_set_style_text_letter_space(title, 2, 0);
  lv_obj_align(title, LV_ALIGN_CENTER, 0, -44);
  set_text(title, L("FIRMWARE UPDATE", "ОНОВЛЕННЯ ПРОШИВКИ"));
  lv_obj_add_flag(layer, LV_OBJ_FLAG_HIDDEN);
}
