// Small shared UX pieces for the round screen (user, 2026-11-16: «ідеї … UI/UX … анімацій … можна все і одразу»):
//   rim_*    a scroll indicator on the right edge of the glass, like watchOS: where you are in a long list
//   accel_*  the crown speeds up when turned fast: long lists (32 worktrees) no longer take 32 detents
#include "deck.h"
#include "motion.h"

// ---- the rim scroll indicator ----
#define RIM_SPAN 70   // degrees of the right edge it uses (centred on 3 o'clock)
#define RIM_MIN 12    // the thumb is never shorter than this

lv_obj_t *rim_create(lv_obj_t *parent)
{
  lv_obj_t *arc = lv_arc_create(parent);
  lv_obj_set_size(arc, 350, 350);
  lv_obj_center(arc);
  lv_arc_set_bg_angles(arc, 360 - RIM_SPAN / 2, RIM_SPAN / 2);
  lv_obj_remove_style(arc, NULL, LV_PART_KNOB);
  lv_obj_clear_flag(arc, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_style_arc_width(arc, 4, LV_PART_MAIN);
  lv_obj_set_style_arc_color(arc, lv_color_hex(0x26272C), LV_PART_MAIN);
  lv_obj_set_style_arc_rounded(arc, true, LV_PART_MAIN);
  lv_obj_set_style_arc_width(arc, 4, LV_PART_INDICATOR);
  lv_obj_set_style_arc_color(arc, lv_color_hex(C_DETAIL), LV_PART_INDICATOR);
  lv_obj_set_style_arc_rounded(arc, true, LV_PART_INDICATOR);
  lv_obj_add_flag(arc, LV_OBJ_FLAG_HIDDEN);
  return arc;
}

// `pos` of `count` items, `visible` of them fit on screen at once: a short list shows no indicator.
void rim_set(lv_obj_t *arc, int pos, int count, int visible)
{
  if (!arc) return;
  if (count <= visible || count < 2) {
    lv_obj_add_flag(arc, LV_OBJ_FLAG_HIDDEN);
    return;
  }
  int thumb = max(RIM_MIN, RIM_SPAN * visible / count);
  int start = (360 - RIM_SPAN / 2) + (RIM_SPAN - thumb) * pos / (count - 1);
  lv_arc_set_angles(arc, start % 360, (start + thumb) % 360);
  lv_obj_clear_flag(arc, LV_OBJ_FLAG_HIDDEN);
}

// ---- the crown's acceleration ----
// Three detents within 150 ms count double, six or more triple. A slow, deliberate turn stays one item a detent, so
// precise picking is untouched.
int accel_step(Accel &a, int step)
{
  // Measured where the detents happen (ui.cpp crown_rate): the UI loop hands a frame's detents over one by one, and
  // gaps measured there tripled a 5-detent test turn into 13 rows (2026-11-16).
  int rate = crown_rate();
  int dir = step > 0 ? 1 : -1;
  int mult = dir != a.dir ? 1 : rate >= 6 ? 3 : rate >= 3 ? 2 : 1;
  a.at = millis();
  a.dir = dir;
  return step * mult;
}

// ---- the list glide (motion.h) ----
static void glide_y(void *obj, int32_t v) { lv_obj_set_style_translate_y((lv_obj_t *)obj, v, 0); }

void list_glide(lv_obj_t *const *objs, int count, int dy)
{
  for (int i = 0; i < count; i++) {
    if (!objs[i] || lv_obj_has_flag(objs[i], LV_OBJ_FLAG_HIDDEN)) continue;
    lv_anim_t a;
    lv_anim_init(&a);
    lv_anim_set_var(&a, objs[i]);
    lv_anim_set_values(&a, dy, 0);
    lv_anim_set_time(&a, MOTION_BASE);
    lv_anim_set_path_cb(&a, lv_anim_path_ease_out);
    lv_anim_set_exec_cb(&a, glide_y);
    lv_anim_start(&a);  // replaces a glide still running on this object
  }
}

// ---- the press and the page entrance (motion.h) ----
static void size_w(void *obj, int32_t v) { lv_obj_set_style_transform_width((lv_obj_t *)obj, v, 0); }
static void size_h(void *obj, int32_t v) { lv_obj_set_style_transform_height((lv_obj_t *)obj, v, 0); }

void press_scale(lv_obj_t *obj, bool down)
{
  if (!obj) return;
  int w = lv_obj_get_width(obj), h = lv_obj_get_height(obj);
  int dw = down ? -max(4, w * 3 / 100) : 0, dh = down ? -max(2, h * 3 / 100) : 0;  // 94 % of the size, as a press
  lv_anim_t a;
  lv_anim_init(&a);
  lv_anim_set_var(&a, obj);
  lv_anim_set_time(&a, MOTION_FAST);
  lv_anim_set_path_cb(&a, down ? lv_anim_path_ease_out : lv_anim_path_overshoot);
  lv_anim_set_values(&a, lv_obj_get_style_transform_width(obj, 0), dw);
  lv_anim_set_exec_cb(&a, size_w);
  lv_anim_start(&a);
  lv_anim_set_values(&a, lv_obj_get_style_transform_height(obj, 0), dh);
  lv_anim_set_exec_cb(&a, size_h);
  lv_anim_start(&a);
}

void page_enter(lv_obj_t *page)
{
  if (!page) return;
  uint32_t n = lv_obj_get_child_cnt(page);
  for (uint32_t i = 0; i < n; i++) {
    lv_obj_t *child = lv_obj_get_child(page, i);
    if (lv_obj_has_flag(child, LV_OBJ_FLAG_HIDDEN)) continue;
    lv_area_t at;
    lv_obj_get_coords(child, &at);
    int delay = max(0, min(80, (at.y1 - 40) / 4));  // top first: a wave down the page
    lv_anim_t a;
    lv_anim_init(&a);
    lv_anim_set_var(&a, child);
    lv_anim_set_values(&a, 14, 0);
    lv_anim_set_time(&a, MOTION_SLOW - 80);
    lv_anim_set_delay(&a, delay);
    lv_anim_set_path_cb(&a, lv_anim_path_ease_out);
    lv_anim_set_exec_cb(&a, glide_y);
    lv_obj_set_style_translate_y(child, 14, 0);  // already down while it waits its turn
    lv_anim_start(&a);
  }
}
