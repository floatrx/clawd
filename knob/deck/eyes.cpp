// Eyes: the screensaver's second style (user, 2026-12-23: «щоб було видно тільки очі… шайба ніби як обличчя»).
// Two white capsules and a small mouth on black, nothing else. An emotion is a few numbers — the eye's size, how far the upper lid
// is down, how high the lower "smile" lid has risen, where the eyes look, the colour — eased toward each frame, so a
// new emotion needs no art. Each eye is one rounded object; its lids are black children it clips: the upper lid a
// rect sliding down, the lower lid a wide circle rising (its round top turns the capsule into the happy ^ dome).
// Only the eyes' own areas redraw (no full-screen motion: the panel draws ~15–20 fps over SPI).
#include "deck.h"
#include <math.h>
#include "sound.h"

#define EYE_GAP 62     // each eye's centre from the screen's centre
#define EYE_Y -16      // the eyes' line, above the centre: room for the mouth
#define MOUTH_Y 86     // the mouth's centre under the eyes' line
#define FRAME_MS 33    // ~30 fps: only two small areas change
#define SPRING 0.25f   // the shape springs to a new mood: stiffness a frame…
#define DAMP 0.30f     // …and the velocity kept a frame (ζ ≈ 0.7: a small overshoot, settled in ~0.4 s)
#define EASE 0.28f     // the colour eases (no overshoot)

struct Face {
  float w, h;     // the capsule
  float top;      // the upper lid, 0 open … 1 shut
  float bot;      // the lower lid's dome, 0 none … 1 shut (happy at ~0.5)
  float x, y;     // where they look, px from rest
  float r, g, b;  // the glow
  float mw, mh;   // the mouth: a small capsule under the eyes (user, 2026-12-23: «додати рот»)
  float mcut;     // a dome from above cuts it into a smile ‿, 0 none … 1 gone
};

static lv_obj_t *layer, *eye[2], *lid_top[2], *lid_bot[2], *mouth, *mouth_cut;
static lv_obj_t *bang, *bell, *zz[3];  // bell: a meeting starts within 2 min (app_meetings.cpp)
static lv_point_t zz_pts[3][4];  // an orange "!" while an agent waits on you; z z Z drifting up while nothing runs
static Face cur, want, vel;  // vel: the spring's velocity, a field of Face each
static String forced;  // "T eyes <mood>": a test holds an emotion
static uint32_t next_blink = 0, blink_at = 0, last_frame = 0;
static bool double_blink = false;

static void colour(Face &f, uint32_t hex)
{
  f.r = (hex >> 16) & 0xFF, f.g = (hex >> 8) & 0xFF, f.b = hex & 0xFF;
}

// The target face for a mood at `now`: the shape plus its own motion (a bounce, a hop).
static void target(const String &mood, uint32_t now)
{
  float t = now / 1000.0f;
  // The eyes stay in place: no glances, no reading sweep (user, 2026-12-23: side-to-side looked like a shaking head).
  // White on black since 2026-12-23 (user): the shape, the lids and the mouth carry the emotion, not a state colour.
  if (mood == "attention") {  // wide, bouncing a little, looking at you; a small "o"
    want = {78, 114, 0, 0, 0, -4 + 5 * sinf(t * 2 * M_PI / 0.7f), 0, 0, 0, 20, 24, 0};
    colour(want, C_INK);
  } else if (mood == "working") {  // narrowed, focused; a short tight line
    want = {72, 78, 0.24f, 0, 0, 8, 0, 0, 0, 18, 6, 0};
    want.h *= 1 + 0.03f * sinf(t * 2 * M_PI / 3.2f);  // a breath, quicker while it works
    colour(want, C_INK);
  } else if (mood == "done") {  // happy ^ ^ and a smile, hopping
    float hop = fabsf(sinf(t * M_PI / 0.55f));
    want = {74, 96, 0, 0.66f, 0, -2 - 10 * hop, 0, 0, 0, 52, 26, 0.62f};
    colour(want, C_INK);
  } else if (mood == "sleep") {  // shut to a line low in the eye, breathing slowly; dim
    want = {70, 92, 0.84f + 0.05f * sinf(t * 2 * M_PI / 4.5f), 0, 0, 12, 0, 0, 0, 14, 5, 0};
    colour(want, 0x6E6C68);
  } else {  // idle: calm; a short line
    want = {64, 96, 0, 0, 0, 0, 0, 0, 0, 28, 6, 0};
    want.h *= 1 + 0.03f * sinf(t * 2 * M_PI / 4.5f);  // a slow breath
    colour(want, C_INK);
  }
}

// The blink (the only motion of idle and working) rides on top of any open mood: the upper lid down and back in ~160 ms, now and then twice.
static float blink_lid(const String &mood, uint32_t now)
{
  if (mood == "sleep") return 0;
  if (!next_blink) next_blink = now + random(1500, 3000);
  if (!blink_at && now >= next_blink) {
    blink_at = now;
    double_blink = random(0, 4) == 0;
  }
  if (!blink_at) return 0;
  uint32_t dt = now - blink_at;
  const uint32_t ONE = 160;
  if (dt < ONE) return 1 - fabsf(1 - 2.0f * dt / ONE);
  if (double_blink && dt >= ONE + 90 && dt < 2 * ONE + 90) return 1 - fabsf(1 - 2.0f * (dt - ONE - 90) / ONE);
  if (dt < (double_blink ? 2 * ONE + 90 : ONE)) return 0;
  blink_at = 0;
  next_blink = now + (mood == "working" ? random(4000, 8000) : random(3000, 6000));
  return 0;
}

static void ease(float &v, float to) { v += (to - v) * EASE; }
static void spring(float &v, float &speed, float to)
{
  speed = speed * DAMP + (to - v) * SPRING;
  v += speed;
}

// The blink squashes the whole eye to a line and widens it a little (user, 2026-12-24: the eyes looked «дешево»;
// a lid sliding over a still capsule read as a shutter, a squash reads as a living eye).
static void place(float blink)
{
  int w = lroundf(cur.w * (1 + 0.14f * blink)), h = max(4L, lroundf(cur.h * (1 - 0.9f * blink)));
  lv_color_t glow = lv_color_make((uint8_t)cur.r, (uint8_t)cur.g, (uint8_t)cur.b);
  lv_color_t shade = lv_color_mix(glow, lv_color_hex(0x7C8598), 175);  // the foot of the eye: a cool grey, for volume
  float top = cur.top;
  for (int i = 0; i < 2; i++) {
    lv_obj_t *e = eye[i];
    lv_obj_set_size(e, w, h);
    lv_obj_set_style_radius(e, min(w, h) * 0.42f, 0);
    lv_obj_align(e, LV_ALIGN_CENTER, (i ? EYE_GAP : -EYE_GAP) + lroundf(cur.x), EYE_Y + lroundf(cur.y));
    lv_obj_set_style_bg_color(e, glow, 0);
    lv_obj_set_style_bg_grad_color(e, shade, 0);
    lv_obj_set_size(lid_top[i], w + 4, lroundf(top * (h + 2)));
    lv_obj_set_pos(lid_top[i], -2, -2);
    int dome = lroundf(w * 1.25f);  // narrower than 1.5 w: the crescent keeps legs, reads as ^
    lv_obj_set_size(lid_bot[i], dome, dome);
    lv_obj_set_pos(lid_bot[i], (w - dome) / 2, h - lroundf(cur.bot * h));
  }
  int mw = lroundf(cur.mw), mh = lroundf(cur.mh);
  lv_obj_set_size(mouth, mw, mh);
  lv_obj_set_style_radius(mouth, LV_RADIUS_CIRCLE, 0);
  lv_obj_align(mouth, LV_ALIGN_CENTER, 0, EYE_Y + MOUTH_Y + lroundf(cur.y));
  lv_obj_set_style_bg_color(mouth, glow, 0);
  lv_obj_set_style_bg_grad_color(mouth, shade, 0);
  int cut = lroundf(mw * 1.25f);  // as the happy lid: narrower than the mouth's 1.5 w keeps the smile's corners up
  lv_obj_set_size(mouth_cut, cut, cut);
  lv_obj_set_pos(mouth_cut, (mw - cut) / 2, lroundf(cur.mcut * mh) - cut);
}

// The signs around the face: "!" over the eyes, bouncing with them; three z's rising and fading in turn.
static void signs(const String &mood, uint32_t now)
{
  bool ringing = meetings_soon(), waiting = mood == "attention" && !ringing, asleep = mood == "sleep";
  if (ringing) {  // a meeting: the bell over the eyes, swinging a little, in place of the "!"
    lv_obj_clear_flag(bell, LV_OBJ_FLAG_HIDDEN);
    lv_obj_align(bell, LV_ALIGN_CENTER, lroundf(4 * sinf(now / 1000.0f * 2 * M_PI / 0.5f)), EYE_Y - 100 + lroundf(cur.y));
  } else {
    lv_obj_add_flag(bell, LV_OBJ_FLAG_HIDDEN);
  }
  if (waiting) {
    lv_obj_clear_flag(bang, LV_OBJ_FLAG_HIDDEN);
    lv_obj_align(bang, LV_ALIGN_CENTER, 0, EYE_Y - 100 + lroundf(cur.y));
  } else {
    lv_obj_add_flag(bang, LV_OBJ_FLAG_HIDDEN);
  }
  // The z's are drawn as strokes, so they can grow past the fonts' 30 px (user, 2026-12-23: «Zzz яскравішими і
  // більшими»): 14 → 34 px as each one rises, bright at the middle of its way.
  for (int i = 0; i < 3; i++) {
    if (!asleep) {
      lv_obj_add_flag(zz[i], LV_OBJ_FLAG_HIDDEN);
      continue;
    }
    float p = fmodf(now / 3000.0f + i / 3.0f, 1.0f);  // each z: 3 s from the eye's corner up and away
    int size = 14 + lroundf(p * 20);
    zz_pts[i][0] = {0, 0}, zz_pts[i][1] = {(lv_coord_t)size, 0};
    zz_pts[i][2] = {0, (lv_coord_t)size}, zz_pts[i][3] = {(lv_coord_t)size, (lv_coord_t)size};
    lv_line_set_points(zz[i], zz_pts[i], 4);
    lv_obj_clear_flag(zz[i], LV_OBJ_FLAG_HIDDEN);
    // A long, slanted path: three z's 1/3 apart must not overlap (the first strokes did, 2026-12-24 shot).
    lv_obj_align(zz[i], LV_ALIGN_CENTER, 70 + lroundf(p * 64), EYE_Y - 34 - lroundf(p * 118));
    lv_obj_set_style_line_opa(zz[i], (lv_opa_t)(255 * sinf(p * M_PI)), 0);
  }
}

void eyes_show()
{
  if (!layer) return;
  lv_obj_clear_flag(layer, LV_OBJ_FLAG_HIDDEN);
  cur.top = 1;  // they open as the saver comes up
  next_blink = blink_at = 0;
}

void eyes_hide()
{
  if (layer) lv_obj_add_flag(layer, LV_OBJ_FLAG_HIDDEN);
}

void eyes_force(const String &mood) { forced = mood == "auto" ? "" : mood; }

String eyes_report() { return forced.length() ? "eyes(" + forced + ")" : "eyes"; }

void eyes_tick(uint32_t now, const String &mood_in)
{
  if (!layer || lv_obj_has_flag(layer, LV_OBJ_FLAG_HIDDEN) || now - last_frame < FRAME_MS) return;
  last_frame = now;
  // No tasks — no agents at all, or none working, waiting or freshly done — is sleep, with its Zzz (user, 2026-12-23).
  // A test can still force the calm "idle" face.
  String mood = forced.length() ? forced : mood_in == "idle" ? String("sleep") : mood_in;
  if (!forced.length() && meetings_soon()) mood = "attention";  // a call is due: the face looks up, wide, at you
  target(mood, now);
  spring(cur.w, vel.w, want.w), spring(cur.h, vel.h, want.h), spring(cur.top, vel.top, want.top);
  spring(cur.bot, vel.bot, want.bot), spring(cur.x, vel.x, want.x), spring(cur.y, vel.y, want.y);
  spring(cur.mw, vel.mw, want.mw), spring(cur.mh, vel.mh, want.mh), spring(cur.mcut, vel.mcut, want.mcut);
  cur.top = fminf(1, fmaxf(0, cur.top)), cur.bot = fminf(1, fmaxf(0, cur.bot)), cur.mcut = fminf(1, fmaxf(0, cur.mcut));
  ease(cur.r, want.r), ease(cur.g, want.g), ease(cur.b, want.b);
  static String shaped;  // a new mood starts with a blink: the change reads as meant, not as a morph
  if (mood != shaped) {
    if (shaped.length() && mood != "sleep" && !blink_at) blink_at = now, double_blink = false;
    shaped = mood;
  }
  place(blink_lid(mood, now));
  signs(mood, now);
  static String said;  // the face's voice: one chirp a mood change (haptics.cpp skips its hum while the face shows)
  if (mood != said) {
    if (said.length()) {
      if (mood == "done") sound_chirp(CHIRP_HAPPY);
      else if (mood == "attention") sound_chirp(CHIRP_QUESTION);
      else if (mood == "sleep") sound_chirp(CHIRP_SLEEPY);
    }
    said = mood;
  }
}

static lv_obj_t *plain(lv_obj_t *parent, lv_color_t bg)
{
  lv_obj_t *o = lv_obj_create(parent);
  lv_obj_set_style_bg_color(o, bg, 0);
  lv_obj_set_style_bg_opa(o, LV_OPA_COVER, 0);
  lv_obj_set_style_border_width(o, 0, 0);
  lv_obj_set_style_pad_all(o, 0, 0);
  lv_obj_set_style_radius(o, 0, 0);
  lv_obj_clear_flag(o, (lv_obj_flag_t)(LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE));
  return o;
}

void eyes_create(lv_obj_t *parent)
{
  lv_color_t bg = lv_color_hex(C_BG);
  layer = plain(parent, bg);  // covers the Clawd style's widgets: LVGL then draws from this layer up
  lv_obj_set_size(layer, 360, 360);
  lv_obj_center(layer);
  for (int i = 0; i < 2; i++) {
    eye[i] = plain(layer, lv_color_hex(C_INK));
    lv_obj_set_style_bg_grad_dir(eye[i], LV_GRAD_DIR_VER, 0);
    lv_obj_set_style_bg_main_stop(eye[i], 110, 0);  // white down to ~40 %, then the shade
    lid_top[i] = plain(eye[i], bg);
    lid_bot[i] = plain(eye[i], bg);
    lv_obj_set_style_radius(lid_bot[i], LV_RADIUS_CIRCLE, 0);
  }
  mouth = plain(layer, lv_color_hex(C_INK));
  lv_obj_set_style_bg_grad_dir(mouth, LV_GRAD_DIR_VER, 0);
  mouth_cut = plain(mouth, bg);
  lv_obj_set_style_radius(mouth_cut, LV_RADIUS_CIRCLE, 0);
  // The "!" is drawn, not a glyph: the 30 px font's "!" was lost next to eyes this size.
  bang = lv_obj_create(layer);
  lv_obj_remove_style_all(bang);
  lv_obj_set_size(bang, 16, 62);
  lv_obj_clear_flag(bang, (lv_obj_flag_t)(LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE));
  lv_obj_t *bar = plain(bang, lv_color_hex(C_ATTENTION)), *dot = plain(bang, lv_color_hex(C_ATTENTION));
  lv_obj_set_size(bar, 14, 40);
  lv_obj_set_style_radius(bar, 7, 0);
  lv_obj_align(bar, LV_ALIGN_TOP_MID, 0, 0);
  lv_obj_set_size(dot, 14, 14);
  lv_obj_set_style_radius(dot, LV_RADIUS_CIRCLE, 0);
  lv_obj_align(dot, LV_ALIGN_BOTTOM_MID, 0, 0);
  lv_obj_add_flag(bang, LV_OBJ_FLAG_HIDDEN);
  // The bell, drawn: a dome, its rim and the clapper, in the Meetings app's amber.
  bell = lv_obj_create(layer);
  lv_obj_remove_style_all(bell);
  lv_obj_set_size(bell, 48, 62);
  lv_obj_clear_flag(bell, (lv_obj_flag_t)(LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE));
  lv_color_t amber = lv_color_hex(0xFFB454);
  lv_obj_t *dome = plain(bell, amber), *rim = plain(bell, amber), *clapper = plain(bell, amber);
  lv_obj_set_size(dome, 34, 42);
  lv_obj_set_style_radius(dome, 17, 0);
  lv_obj_align(dome, LV_ALIGN_TOP_MID, 0, 0);
  lv_obj_set_size(rim, 48, 8);
  lv_obj_set_style_radius(rim, 4, 0);
  lv_obj_align(rim, LV_ALIGN_TOP_MID, 0, 38);
  lv_obj_set_size(clapper, 12, 12);
  lv_obj_set_style_radius(clapper, LV_RADIUS_CIRCLE, 0);
  lv_obj_align(clapper, LV_ALIGN_BOTTOM_MID, 0, 0);
  lv_obj_add_flag(bell, LV_OBJ_FLAG_HIDDEN);
  for (int i = 0; i < 3; i++) {
    zz[i] = lv_line_create(layer);
    lv_obj_set_style_line_width(zz[i], 4, 0);
    lv_obj_set_style_line_rounded(zz[i], true, 0);
    lv_obj_set_style_line_color(zz[i], lv_color_hex(C_DETAIL), 0);  // brighter than the old muted grey
    lv_obj_add_flag(zz[i], LV_OBJ_FLAG_HIDDEN);
  }
  cur = {64, 96, 1, 0, 0, 0, 0xF1, 0xEF, 0xE9, 28, 6, 0};
  place(0);
  lv_obj_add_flag(layer, LV_OBJ_FLAG_HIDDEN);
}
