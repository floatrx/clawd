// The PDM microphone (MSM261D4030H1CPM: clock GPIO45, data GPIO46, L/R strapped low). The S3 receives PDM only on
// I2S0 (sound.c plays on I2S1). Two uses:
//   - dictation: while the finger is held, 100 ms blocks are cleaned (DC removed, +18 dB), IMA-ADPCM encoded (4 bit,
//     8 KB/s) and streamed to the relay as `V` lines, which transcribes them (.work/notes/knob-dictation.md);
//   - the spike, `T mic <seconds>`: PSRAM recording, dBFS per 100 ms, the samples as `MIC <base64>` lines.
#include "deck.h"
#include <math.h>
#include <utility>
#include "driver/i2s_pdm.h"
#include "mbedtls/base64.h"

#define MIC_CLK GPIO_NUM_45
#define MIC_DATA GPIO_NUM_46
#define RATE 16000
#define MAX_SECONDS 30

#define BLOCK 512         // 32 ms: one FFT and one V line each, ~31 a second (the equalizer moves at that rate)
#define BANDS 32
#define GAIN 8            // +18 dB: speech at 20–30 cm reads −40 dBFS raw
#define DICTATE_MAX_S 60

static i2s_chan_handle_t rx = nullptr;
static int16_t *samples = nullptr;
static volatile bool busy = false;

static bool mic_open()
{
  if (rx) return true;
  i2s_chan_config_t chan = I2S_CHANNEL_DEFAULT_CONFIG(I2S_NUM_0, I2S_ROLE_MASTER);
  if (i2s_new_channel(&chan, nullptr, &rx) != ESP_OK) return false;
  i2s_pdm_rx_config_t cfg = {
      .clk_cfg = I2S_PDM_RX_CLK_DEFAULT_CONFIG(RATE),
      .slot_cfg = I2S_PDM_RX_SLOT_DEFAULT_CONFIG(I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO),
      .gpio_cfg = {.clk = MIC_CLK, .din = MIC_DATA, .invert_flags = {.clk_inv = false}},
  };
  if (i2s_channel_init_pdm_rx_mode(rx, &cfg) != ESP_OK) {
    Serial.printf("mic: no DMA memory · dma free %u, largest %u · internal free %u\n", (unsigned)heap_caps_get_free_size(MALLOC_CAP_DMA),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_DMA), (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    i2s_del_channel(rx);
    rx = nullptr;
    return false;
  }
  return true;
}

static void dump(int n)
{
  // 3 × 1024 bytes of samples per line → 4096 base64 characters.
  static unsigned char b64[4200];
  const uint8_t *bytes = (const uint8_t *)samples;
  size_t total = n * 2;
  Serial.printf("MIC BEGIN rate=%d samples=%d\n", RATE, n);
  for (size_t at = 0; at < total; at += 3072) {
    size_t len = min((size_t)3072, total - at), out = 0;
    mbedtls_base64_encode(b64, sizeof(b64), &out, bytes + at, len);
    b64[out] = 0;
    Serial.printf("MIC %s\n", (const char *)b64);
    vTaskDelay(1);  // let the USB FIFO drain
  }
  Serial.println("MIC END");
}

static void record_task(void *arg)
{
  int seconds = (int)(intptr_t)arg;
  int n = RATE * seconds;
  if (!mic_open()) {
    Serial.println("mic: cannot open I2S0 PDM RX");
  } else {
    i2s_channel_enable(rx);
    // The first ~100 ms after enabling is the mic's start-up thump: read it and drop it.
    static int16_t junk[1600];
    size_t got = 0;
    i2s_channel_read(rx, junk, sizeof(junk), &got, 1000);
    size_t at = 0;
    while (at < (size_t)n) {
      size_t want = min((size_t)1600, n - at) * 2;
      if (i2s_channel_read(rx, samples + at, want, &got, 1000) != ESP_OK || !got) break;
      at += got / 2;
    }
    i2s_channel_disable(rx);
    // Levels: DC offset, then RMS per 100 ms in dBFS, and the peak.
    double sum = 0;
    for (size_t i = 0; i < at; i++) sum += samples[i];
    double dc = at ? sum / at : 0;
    int peak = 0;
    String line = "mic: dbfs/100ms";
    for (size_t w = 0; w + 1600 <= at; w += 1600) {
      double acc = 0;
      for (size_t i = w; i < w + 1600; i++) {
        double v = samples[i] - dc;
        acc += v * v;
        peak = max(peak, (int)fabs(v));
      }
      double rms = sqrt(acc / 1600);
      line += " " + String(rms > 0 ? (int)lround(20 * log10(rms / 32768)) : -99);
    }
    Serial.printf("mic: %u samples, dc %.0f, peak %d (%d dBFS)\n", (unsigned)at, dc, peak,
                  peak ? (int)lround(20 * log10(peak / 32768.0)) : -99);
    Serial.println(line);
    dump(at);
  }
  busy = false;
  vTaskDelete(nullptr);
}

void mic_test(int seconds)
{
  if (busy) return;
  seconds = max(1, min(MAX_SECONDS, seconds));
  if (!samples) samples = (int16_t *)ps_malloc(RATE * MAX_SECONDS * 2);
  if (!samples) {
    Serial.println("mic: no PSRAM for the buffer");
    return;
  }
  busy = true;
  Serial.printf("mic: recording %d s\n", seconds);
  // An internal-RAM stack: the default for xTaskCreate (task stacks are internal unless asked otherwise).
  xTaskCreatePinnedToCore(record_task, "mic", 6144, (void *)(intptr_t)seconds, 5, nullptr, 0);
}

// Tests only (T tls … mic, .work/plans/knob-remote.md phase 0): opens the mic as a dictation does and reads `ms` of audio
// into PSRAM, with a TLS connection held open by the caller. Returns the bytes read, or -1 when I2S found no DMA memory.
int mic_probe(int ms)
{
  if (busy || !mic_open()) return -1;
  static int16_t *buf = nullptr;
  if (!buf) buf = (int16_t *)ps_malloc(RATE * 2 * 3);
  if (!buf) return -1;
  i2s_channel_enable(rx);
  size_t at = 0, got = 0, want = min((size_t)(RATE * 2 * ms / 1000), (size_t)(RATE * 2 * 3));
  while (at < want && i2s_channel_read(rx, (uint8_t *)buf + at, min((size_t)3200, want - at), &got, 1000) == ESP_OK && got) at += got;
  i2s_channel_disable(rx);
  return (int)at;
}

// ---- dictation ----

static volatile bool dictating = false;
static volatile bool send_on_stop = false;  // how the task ends the stream after its last block: end or cancel
static volatile int level_db = -90;  // the last block's RMS, dBFS (after gain): the UI's meter
static volatile float bands[BANDS];  // the last block's spectrum, 0…1 per band, low → high (the equalizer)

// A plain radix-2 FFT, in place: 512 points every 32 ms is ~5k butterflies, nothing for the S3.
static void fft(float *re, float *im, int n)
{
  for (int i = 1, j = 0; i < n; i++) {
    int bit = n >> 1;
    for (; j & bit; bit >>= 1) j ^= bit;
    j ^= bit;
    if (i < j) std::swap(re[i], re[j]), std::swap(im[i], im[j]);
  }
  for (int len = 2; len <= n; len <<= 1) {
    float a = -2 * M_PI / len, wr = cosf(a), wi = sinf(a);
    for (int i = 0; i < n; i += len) {
      float cr = 1, ci = 0;
      for (int k = 0; k < len / 2; k++) {
        float *ur = &re[i + k], *ui = &im[i + k], *vr = &re[i + k + len / 2], *vi = &im[i + k + len / 2];
        float tr = *vr * cr - *vi * ci, ti = *vr * ci + *vi * cr;
        *vr = *ur - tr, *vi = *ui - ti;
        *ur += tr, *ui += ti;
        float nr = cr * wr - ci * wi;
        ci = cr * wi + ci * wr, cr = nr;
      }
    }
  }
}

// 32 log-spaced bands from ~90 Hz to ~7.5 kHz (speech lives there), each mapped −62…−12 dB → 0…1.
static void spectrum(const int16_t *pcm)
{
  static float re[BLOCK], im[BLOCK], window[BLOCK];
  static bool ready = false;
  if (!ready) {
    for (int i = 0; i < BLOCK; i++) window[i] = 0.5f - 0.5f * cosf(2 * M_PI * i / (BLOCK - 1));  // Hann
    ready = true;
  }
  for (int i = 0; i < BLOCK; i++) re[i] = pcm[i] * window[i] / 32768.0f, im[i] = 0;
  fft(re, im, BLOCK);
  const float lo = 3, hi = 240;  // FFT bins (31.25 Hz each)
  for (int b = 0; b < BANDS; b++) {
    int from = (int)(lo * powf(hi / lo, (float)b / BANDS)), to = max(from + 1, (int)(lo * powf(hi / lo, (float)(b + 1) / BANDS)));
    float peak = 0;
    for (int k = from; k < to; k++) peak = fmaxf(peak, sqrtf(re[k] * re[k] + im[k] * im[k]));
    float db = 20 * log10f(peak / (BLOCK / 4) + 1e-9f);
    bands[b] = fmaxf(0, fminf(1, (db + 62) / 50));
  }
}
// One dictation task for the whole boot, its stack in PSRAM, woken per dictation (2026-12-08): a fresh 8 KB task in
// internal RAM failed to start once the heap was down to ~30 KB, fragmented — the screen jumped to TRANSCRIBING,
// "no answer from the Mac" 30 s later, and `dictating` stayed set, so every later hold said "the microphone is busy".
// The task does no flash writes, so a PSRAM stack is safe; it never deletes itself (a caps task cannot, on older IDF).
static TaskHandle_t dictate_handle = nullptr;
static volatile bool dictate_running = false;  // a session is in the task: recording, then ending the stream

// IMA ADPCM (the classic DVI table): 16-bit samples → 4-bit codes, two per byte, low nibble first.
static const int16_t STEPS[89] = {7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60,
    66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428,
    4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623,
    27086, 29794, 32767};
static const int8_t INDEX_SHIFT[16] = {-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8};

struct Adpcm {
  int predictor = 0, index = 0;
  uint8_t encode(int sample)
  {
    int step = STEPS[index], diff = sample - predictor;
    uint8_t code = 0;
    if (diff < 0) code = 8, diff = -diff;
    int delta = step >> 3;
    if (diff >= step) code |= 4, diff -= step, delta += step;
    step >>= 1;
    if (diff >= step) code |= 2, diff -= step, delta += step;
    step >>= 1;
    if (diff >= step) code |= 1, delta += step;
    predictor += (code & 8) ? -delta : delta;
    predictor = max(-32768, min(32767, predictor));
    index = max(0, min(88, index + INDEX_SHIFT[code]));
    return code;
  }
};

static void dictate_session()
{
  static int16_t block[BLOCK];
  static uint8_t packed[BLOCK / 2];
  static unsigned char b64[BLOCK];
  Adpcm adpcm;
  float dc = 0;
  bool first = true;
  uint32_t until = millis() + DICTATE_MAX_S * 1000;
  push_voice("V {\"start\":true}");
  i2s_channel_enable(rx);
  size_t got = 0;
  i2s_channel_read(rx, block, sizeof(block), &got, 1000);  // the start-up thump
  while (dictating && millis() < until) {
    if (i2s_channel_read(rx, block, sizeof(block), &got, 1000) != ESP_OK || got < sizeof(block)) break;
    if (first) {  // start the DC estimate where the signal is, not at 0
      long sum = 0;
      for (int i = 0; i < BLOCK; i++) sum += block[i];
      dc = sum / (float)BLOCK;
      first = false;
    }
    double acc = 0;
    for (int i = 0; i < BLOCK; i += 2) {
      int s[2];
      for (int k = 0; k < 2; k++) {
        dc += (block[i + k] - dc) * 0.001f;  // a slow high-pass: the mic's offset drifts a little
        int v = (int)((block[i + k] - dc) * GAIN);
        v = max(-32768, min(32767, v));
        acc += (double)v * v;
        s[k] = adpcm.encode(v);
      }
      packed[i / 2] = (uint8_t)(s[0] | (s[1] << 4));
    }
    static int16_t clean[BLOCK];  // the cleaned block, for the spectrum
    for (int i = 0; i < BLOCK; i++) clean[i] = (int16_t)max(-32768, min(32767, (int)((block[i] - dc) * GAIN)));
    spectrum(clean);
    double rms = sqrt(acc / BLOCK);
    level_db = rms > 0 ? (int)lround(20 * log10(rms / 32768)) : -90;
    size_t out = 0;
    mbedtls_base64_encode(b64, sizeof(b64), &out, packed, sizeof(packed));
    b64[out] = 0;
    push_voice(String("V ") + (const char *)b64);
  }
  i2s_channel_disable(rx);
  // After the last block, so the relay never gets audio past the end: the time limit sends what there is.
  bool limit = dictating;
  dictating = false;
  push_voice(limit || send_on_stop ? "V {\"end\":true}" : "V {\"cancel\":true}");
}

static void dictate_task(void *)
{
  for (;;) {
    ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
    dictate_session();
    dictate_running = false;
  }
}

bool dictation_start()
{
  if (dictating || dictate_running || busy) return false;
  if (!mic_open()) return false;
  if (!dictate_handle &&
      xTaskCreatePinnedToCoreWithCaps(dictate_task, "dictate", 8192, nullptr, 5, &dictate_handle, 0, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT) != pdPASS) {
    dictate_handle = nullptr;
    Serial.println("dictate: no memory for the task");
    return false;  // nothing left set: the next hold tries again
  }
  dictating = true;
  dictate_running = true;
  level_db = -90;
  xTaskNotifyGive(dictate_handle);
  return true;
}

// The finger left (send = true) or the user cancelled. The relay transcribes on `end`.
void dictation_stop(bool send)
{
  if (!dictating) return;
  send_on_stop = send;
  dictating = false;  // the task finishes its block and ends the stream
}

bool dictation_recording() { return dictate_running; }

int dictation_level() { return level_db; }

void dictation_bands(float *out)
{
  for (int b = 0; b < BANDS; b++) out[b] = dictating ? bands[b] : 0;
}
