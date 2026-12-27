// Motion tokens and shared motion helpers for the knob (.work/plans/knob-motion.md, phase 3). One place to tune
// how fast things move: small, local motion only — never a fade or zoom over the whole screen (user, 2026-11-16).
#pragma once
#include "lvgl.h"

#define MOTION_FAST 120  // ms: a press, a tick
#define MOTION_BASE 200  // ms: a list glides one row
#define MOTION_SLOW 320  // ms: something enters or leaves

// A list re-labelled for its new focus glides into place: every object starts `dy` px off (the side the new rows
// come from) and eases to rest. Call it right after the labels change; a quick crown restarts the glide.
void list_glide(lv_obj_t *const *objs, int count, int dy);

// A press under the finger: the object shrinks a few px (MOTION_FAST) and springs back on release.
void press_scale(lv_obj_t *obj, bool down);
// An app's page enters: its children rise a few px into place, top first (MOTION_SLOW). Only translate, never a
// fade: apps own their objects' opacity.
void page_enter(lv_obj_t *page);
