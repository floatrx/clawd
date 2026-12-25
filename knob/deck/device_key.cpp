// The knob's own key (.work/plans/knob-device-key.md; user, 2026-12-24: «тільки вона може керувати сесіями чи моїм
// маком»). 32 random bytes made on the first boot and kept in NVS; the Mac learns them once over the bonded BLE link (the
// "E" line → the relay → the bridge's /api/enrol on localhost). Every Wi-Fi request is signed with it and every answer
// checked against it, so the bridge token is not in this firmware and a look-alike bridge (an mDNS spoof) gets nothing.
// The key never goes to Serial, a T report or the relay's log.
#include "deck.h"
#include <Preferences.h>
#include <HTTPClient.h>
#include "esp_random.h"
#include "mbedtls/md.h"

static String key_hex, key_id;

static String hex(const uint8_t *bytes, size_t n)
{
  static const char digits[] = "0123456789abcdef";
  String out;
  out.reserve(n * 2);
  for (size_t i = 0; i < n; i++) out += digits[bytes[i] >> 4], out += digits[bytes[i] & 15];
  return out;
}

static String sha256_bytes(const uint8_t *data, size_t len)
{
  uint8_t out[32];
  mbedtls_md(mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), data, len, out);
  return hex(out, sizeof out);
}

static String sha256_hex(const String &text) { return sha256_bytes((const uint8_t *)text.c_str(), text.length()); }

static String hmac_hex(const String &text)
{
  uint8_t out[32];
  mbedtls_md_hmac(mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), (const uint8_t *)key_hex.c_str(), key_hex.length(),
                  (const uint8_t *)text.c_str(), text.length(), out);
  return hex(out, sizeof out);
}

// setup() (loopTask: an internal stack, so the first boot's NVS write is safe).
void device_key_init()
{
  Preferences prefs;
  prefs.begin("clawd", false);
  key_hex = prefs.getString("devKey", "");
  if (key_hex.length() != 64) {
    uint8_t raw[32];
    esp_fill_random(raw, sizeof raw);
    key_hex = hex(raw, sizeof raw);
    prefs.putString("devKey", key_hex);
  }
  prefs.end();
  key_id = sha256_hex(key_hex).substring(0, 8);
}

const String &device_key_id() { return key_id; }

// The enrolment line for the relay (BLE only).
String device_key_line() { return "{\"id\":\"" + key_id + "\",\"key\":\"" + key_hex + "\"}"; }

// Signs a request on `http` (after begin): method, target, time, nonce and the body's SHA-256 — the bridge's
// core.signedText. False while the clock is unset (the bridge allows ±120 s).
static bool sign_hash(HTTPClient &http, const char *method, const String &target, const String &body_hash, String &nonce)
{
  time_t now = time(nullptr);
  if (now < 1700000000) return false;
  uint8_t raw[8];
  esp_fill_random(raw, sizeof raw);
  nonce = hex(raw, sizeof raw);
  String t = String((long)now);
  String text = String(method) + "\n" + target + "\n" + t + "\n" + nonce + "\n" + body_hash;
  http.addHeader("X-Clawd-Device", key_id);
  http.addHeader("X-Clawd-Time", t);
  http.addHeader("X-Clawd-Nonce", nonce);
  http.addHeader("X-Clawd-Sig", hmac_hex(text));
  return true;
}

bool device_sign(HTTPClient &http, const char *method, const String &target, const String &body, String &nonce)
{
  return sign_hash(http, method, target, sha256_hex(body), nonce);
}

// A binary body (a recording): a String would stop at its first zero byte.
bool device_sign_bytes(HTTPClient &http, const char *method, const String &target, const uint8_t *body, size_t len, String &nonce)
{
  return sign_hash(http, method, target, sha256_bytes(body, len), nonce);
}

// The bridge signs its answer to a signed request: hmac(key, nonce \n sha256(body)). Anything else is not our bridge.
bool device_answer_ok(const String &nonce, const String &body, const String &sig)
{
  return sig.length() == 64 && sig.equalsIgnoreCase(hmac_hex(nonce + "\n" + sha256_hex(body)));
}
