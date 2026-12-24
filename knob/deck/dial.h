// The main page's living dial (dial.cpp): one ring of radial bars round the rim, a sector a workspace.
#pragma once
#include "lvgl.h"

enum DialKind : uint8_t { DIAL_EMPTY, DIAL_IDLE, DIAL_DONE, DIAL_WORKING, DIAL_ATTENTION };

struct DialSector {
  uint32_t color;
  DialKind kind;
};

void dial_create(lv_obj_t *parent);
void dial_set(const DialSector *sectors, int count, int selected);
// Every loop pass. `pos` is the dial's turn in workspaces (eases to the selection); `visible`: the main page is on screen.
void dial_tick(uint32_t now, float pos, bool visible);
