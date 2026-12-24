// The main page's living dial (user, 2026-12-24: the aura and the rings «не дуже подобається … диктовка виглядає
// набагато крутішою і живішою»). One ring of radial bars round the rim, drawn as dictation draws its equalizer:
// opaque pixels into a PSRAM canvas. The ring is cut into one sector a workspace, a small hill of bars in its state's
// colour; the chosen one sits at 12 o'clock, taller, full colour, white tips. The bars are the agent's "voice":
// working ripples, waiting beats like a heart, done and idle stand still. Nothing is drawn while all is still, and
// only the ring's band is invalidated. .work/plans/knob-motion.md
#include "deck.h"
#include "dial.h"
#include <math.h>

#define SLOTS 96        // bar places round the whole ring
#define R_IN 150        // the bars stand on this circle (the text stays inside ~150)
#define LEN_SEL 29      // the chosen sector's tallest bar
#define LEN_OTHER 12    // the others'
#define CLEAR_IN 146    // the band cleared and redrawn each frame
#define CLEAR_OUT 180
#define FRAME_MS 33
#define MAX_SECTORS 48

static lv_obj_t *canvas;
static lv_color_t *buf;
static DialSector sectors[MAX_SECTORS];
static int count = 0, selected = 0;
static float shown[SLOTS + MAX_SECTORS];  // each bar's eased height, 0…1
static float weight[MAX_SECTORS];        // each sector's eased "chosen" weight, 0…1
static float last_pos = -1;
static bool dirty = true, was_visible = false;
static uint32_t last_frame = 0;

void dial_set(const DialSector *s, int n, int sel)
{
  n = min(n, MAX_SECTORS);
  bool changed = n != count || sel != selected;
  for (int i = 0; i < n && !changed; i++) changed = s[i].color != sectors[i].color || s[i].kind != sectors[i].kind;
  if (!changed) return;
  if (n != count) {
    for (int i = 0; i < MAX_SECTORS; i++) weight[i] = i == sel ? 1 : 0;  // a new list: no grow from a stale place
  }
  memcpy(sectors, s, n * sizeof(DialSector));
  count = n;
  selected = sel;
  dirty = true;
}

static int bars_in(int n) { return n <= 1 ? SLOTS : max(1, (int)lroundf((float)SLOTS / n) - 1); }

// A heartbeat: lub at 0, dub at 0.2 s, every 1.2 s; 0…1.
static float beat(float t)
{
  float p = fmodf(t, 1.2f);
  float lub = expf(-p * 9), dub = p >= 0.2f ? 0.7f * expf(-(p - 0.2f) * 9) : 0;
  return fminf(1, fmaxf(lub, dub));
}

// The target height of bar j of cnt in sector i at time t.
static float height(int i, int j, int cnt, float t)
{
  const DialSector &s = sectors[i];
  float hill = cnt > 1 && count > 1 ? powf(sinf(M_PI * (j + 0.5f) / cnt), 0.7f) : 1;
  switch (s.kind) {
    case DIAL_EMPTY: return 0;
    case DIAL_IDLE: return 0.1f;
    case DIAL_DONE: return 0.2f + 0.45f * hill;
    case DIAL_WORKING: {  // two waves running clockwise through the bars, as a voice's spectrum
      float a = fabsf(sinf(j * 0.75f - t * 4.4f + i * 1.7f));
      float b = 0.55f + 0.45f * sinf(j * 0.29f + t * 2.3f + i);
      return hill * (0.22f + 0.78f * a * b);
    }
    case DIAL_ATTENTION: {  // the beat spreads from the sector's middle out
      float from_mid = fabsf(j - (cnt - 1) / 2.0f) / fmaxf(1, cnt / 2.0f);
      return hill * (0.25f + 0.75f * beat(t - from_mid * 0.16f));
    }
  }
  return 0;
}

static inline void dot(int x, int y, lv_color_t c)  // a 3 × 3 px brush
{
  for (int yy = y - 1; yy <= y + 1; yy++) {
    if (yy < 0 || yy >= 360) continue;
    lv_color_t *row = buf + yy * 360;
    for (int xx = x - 1; xx <= x + 1; xx++) {
      if (xx >= 0 && xx < 360) row[xx] = c;
    }
  }
}

static void clear_band()
{
  for (int y = 0; y < 360; y++) {
    int dy = y - 180;
    if (abs(dy) >= CLEAR_OUT) continue;
    int xo = (int)sqrtf((float)(CLEAR_OUT * CLEAR_OUT - dy * dy)) + 1;
    int xi = abs(dy) < CLEAR_IN ? (int)sqrtf((float)(CLEAR_IN * CLEAR_IN - dy * dy)) : 0;
    int x0 = max(0, 180 - xo), x1 = min(359, 180 + xo);
    lv_color_t *row = buf + y * 360;
    if (xi) {
      memset(row + x0, 0, (180 - xi - x0 + 1) * sizeof(lv_color_t));
      memset(row + 180 + xi, 0, (x1 - (180 + xi) + 1) * sizeof(lv_color_t));
    } else {
      memset(row + x0, 0, (x1 - x0 + 1) * sizeof(lv_color_t));
    }
  }
}

// Only the band redraws: horizontal strips round the annulus (≤ 24 areas, under LVGL's 32).
static void invalidate_band()
{
  const int STRIP = 30;
  for (int y0 = 0; y0 < 360; y0 += STRIP) {
    int y1 = y0 + STRIP - 1;
    int near = (y0 <= 180 && y1 >= 180) ? 0 : min(abs(y0 - 180), abs(y1 - 180));
    int far = max(abs(y0 - 180), abs(y1 - 180));
    if (near >= CLEAR_OUT) continue;
    int xo = (int)sqrtf((float)(CLEAR_OUT * CLEAR_OUT - near * near)) + 2;
    int xi = far < CLEAR_IN ? (int)sqrtf((float)(CLEAR_IN * CLEAR_IN - far * far)) - 2 : 0;
    lv_area_t a;
    a.y1 = y0, a.y2 = y1;
    if (xi > 0) {
      a.x1 = 180 - xo, a.x2 = 180 - xi;
      lv_obj_invalidate_area(canvas, &a);
      a.x1 = 180 + xi, a.x2 = 180 + xo;
      lv_obj_invalidate_area(canvas, &a);
    } else {
      a.x1 = 180 - xo, a.x2 = 180 + xo;
      lv_obj_invalidate_area(canvas, &a);
    }
  }
}

void dial_tick(uint32_t now, float pos, bool visible)
{
  if (!canvas) return;
  if (!visible) {
    was_visible = false;
    return;
  }
  if (!was_visible) dirty = true, was_visible = true;
  if (now - last_frame < FRAME_MS) return;
  bool alive = false;
  for (int i = 0; i < count; i++) alive |= sectors[i].kind == DIAL_WORKING || sectors[i].kind == DIAL_ATTENTION;
  bool sliding = fabsf(pos - last_pos) > 0.0005f;
  bool settling = false;
  for (int i = 0; i < count; i++) settling |= fabsf(weight[i] - (i == selected)) > 0.01f;
  static bool easing = false;  // the bars still moving toward their targets
  if (!alive && !sliding && !settling && !easing && !dirty) return;
  last_frame = now;
  last_pos = pos;
  dirty = false;
  easing = false;

  float t = now / 1000.0f;
  clear_band();
  lv_color_t white = lv_color_hex(0xFFFFFF), black = lv_color_black();
  const float step = 2 * M_PI / SLOTS;
  int k = 0;
  if (!count) {  // no workspaces: a still ring of grey dots
    for (int j = 0; j < SLOTS; j++) {
      float a = j * step - M_PI / 2;
      dot(180 + lroundf(R_IN * cosf(a)), 180 + lroundf(R_IN * sinf(a)), lv_color_hex(0x2A2A2A));
    }
  }
  for (int i = 0; i < count; i++) {
    float &w = weight[i];
    w += ((i == selected) - w) * 0.22f;
    int cnt = bars_in(count);
    float mid = -M_PI / 2 + (i - pos) * 2 * M_PI / max(1, count);
    lv_color_t base = lv_color_hex(sectors[i].kind == DIAL_EMPTY ? 0x444444 : sectors[i].color);
    lv_color_t col = lv_color_mix(base, black, (lv_opa_t)(140 + 115 * w));  // dimmed by mixing, never by opacity
    int len_max = LEN_OTHER + lroundf((LEN_SEL - LEN_OTHER) * w);
    for (int j = 0; j < cnt; j++, k++) {
      float target = height(i, j, cnt, t);
      float &h = shown[min(k, SLOTS + MAX_SECTORS - 1)];
      float d = target - h;
      h += d * (d > 0 ? 0.55f : 0.22f);  // fast up, slow down, as the equalizer
      easing |= fabsf(d) > 0.01f;
      float a = mid + (j - (cnt - 1) / 2.0f) * step;
      float ca = cosf(a), sa = sinf(a);
      int len = 1 + lroundf(h * len_max);
      for (int r = 0; r < len; r++) {
        lv_color_t c = col;
        if (len > 6 && r >= len - 3 && w > 0.5f) c = lv_color_mix(white, col, (lv_opa_t)(255 * (w - 0.5f) * 2));
        else if (len > 3) c = lv_color_mix(col, black, (lv_opa_t)(150 + 105 * r / len));  // darker at the foot
        dot(180 + lroundf((R_IN + r) * ca), 180 + lroundf((R_IN + r) * sa), c);
      }
    }
  }
  invalidate_band();
}

void dial_create(lv_obj_t *parent)
{
  buf = (lv_color_t *)ps_malloc(360 * 360 * sizeof(lv_color_t));
  if (!buf) return;
  memset(buf, 0, 360 * 360 * sizeof(lv_color_t));  // C_BG is black
  canvas = lv_canvas_create(parent);
  lv_canvas_set_buffer(canvas, buf, 360, 360, LV_IMG_CF_TRUE_COLOR);
  lv_obj_center(canvas);
  lv_obj_clear_flag(canvas, LV_OBJ_FLAG_CLICKABLE);
}
