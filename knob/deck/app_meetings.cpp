// Meetings, an app in the hub (.work/plans/knob-next-meeting.md; user, 2026-12-23): never miss a call, join it with
// one tap. The next meeting big — its title, "in 12 min" / "now · 5 min left", the calendar small — and an arc round
// the rim that empties as it nears (full = 60 min out): blue, amber from 2 min, red while it runs.
//   crown: the later meetings · tap: join (the meeting's link on the Mac; without one, Calendar shows it)
//   hold: show it in Calendar
// Two minutes before each meeting a banner says so in any app (needs-you haptic; quiet at night) and the face on the
// Eyes saver gets a bell (meetings_soon()). Data: the bridge's GET /api/meetings (EventKit, Clawd Calendar.app) via the
// relay's N line. Titles never go to a log or a T report.
#include "deck.h"
#include <set>
#include <time.h>

#define WARN_S 120     // the banner and the bell: this long before the start
#define BELL_AFTER_S 300  // the bell stays this long after the start, unless a tap took it away
#define FULL_S 3600    // the arc is full this far out

static lv_obj_t *page, *arc, *when_label, *title_label, *cal_label, *time_label, *hint_label, *more_label;
static std::vector<MeetingItem> list;
static String error;
static bool loaded = false;
static uint32_t seen_version = 0;
static int sel = 0;
static std::set<String> warned;  // the meetings already announced: one banner each
static String bell_off;          // the meeting whose bell a tap took away

static int64_t now_ms() { return (int64_t)time(nullptr) * 1000; }

static String clock_of(int64_t ms)  // "14:30", the Mac's local time
{
  time_t local = (time_t)(ms / 1000) + tz_offset_min() * 60;
  struct tm t;
  gmtime_r(&local, &t);
  char buf[8];
  snprintf(buf, sizeof buf, "%02d:%02d", t.tm_hour, t.tm_min);
  return buf;
}

static String span(int64_t ms)  // "12 min" · "1 h 5 min"
{
  int minutes = (int)((ms + 59999) / 60000);
  if (minutes < 60) return String(minutes) + L(" min", " хв");
  return String(minutes / 60) + L(" h", " год") + (minutes % 60 ? " " + String(minutes % 60) + L(" min", " хв") : "");
}

static void paint()
{
  lv_obj_add_flag(more_label, LV_OBJ_FLAG_HIDDEN);
  if (!loaded || list.empty()) {
    lv_arc_set_value(arc, 0);
    set_text(when_label, "");
    set_text(cal_label, "");
    set_text(time_label, "");
    set_text(hint_label, "");
    set_text(title_label, !loaded ? (error.length() ? error : String(L("reading the calendar…", "читаю календар…")))
                                  : L("No more meetings today", "Сьогодні більше немає зустрічей"));
    lv_obj_set_style_text_color(title_label, lv_color_hex(C_MUTED), 0);
    return;
  }
  sel = constrain(sel, 0, (int)list.size() - 1);
  const MeetingItem &m = list[sel];
  int64_t now = now_ms(), to_start = m.start - now;
  bool running = to_start <= 0, soon = !running && to_start <= WARN_S * 1000LL;
  uint32_t color = running ? 0xFF4B4B : soon ? C_ATTENTION : C_WORKING;
  set_text(when_label, running ? L("NOW · ", "ЗАРАЗ · ") + span(m.end - now) + L(" left", " лишилось")
                               : L("IN ", "ЧЕРЕЗ ") + span(to_start));
  lv_obj_set_style_text_color(when_label, lv_color_hex(color), 0);
  set_text(title_label, m.title.length() ? m.title : L("(no title)", "(без назви)"));
  lv_obj_set_style_text_color(title_label, lv_color_hex(C_INK), 0);
  set_text(time_label, clock_of(m.start) + "–" + clock_of(m.end));
  set_text(cal_label, m.calendar);
  set_text(hint_label, m.link ? L("tap: join", "тап: приєднатись") : L("tap: open in Calendar", "тап: відкрити в Календарі"));
  // The arc: how near it is (full an hour out, empty at the start); while it runs, how much is left.
  int value = running ? (int)(1000LL * (m.end - now) / max((int64_t)1, m.end - m.start))
                      : (int)(1000LL * min(to_start, (int64_t)FULL_S * 1000) / (FULL_S * 1000LL));
  lv_arc_set_value(arc, constrain(value, 0, 1000));
  lv_obj_set_style_arc_color(arc, lv_color_hex(color), LV_PART_INDICATOR);
  if (list.size() > 1) {
    set_text(more_label, String(sel + 1) + " / " + String(list.size()));
    lv_obj_clear_flag(more_label, LV_OBJ_FLAG_HIDDEN);
  }
}

static void take()
{
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  bool fresh = shared.meetings_version != seen_version;
  if (fresh) {
    seen_version = shared.meetings_version;
    list = shared.meetings;
    error = shared.meetings_error;
    loaded = shared.meetings_loaded;
  }
  xSemaphoreGive(shared_mux);
  if (!fresh) return;
  if (error == "no calendar access") error = L("no calendar access — allow Clawd Calendar in System Settings",
                                               "немає доступу до календаря — дозволь Clawd Calendar у Налаштуваннях");
}

// Every frame, shown or not: the 2-minute banner, once a meeting.
static void warn()
{
  int64_t now = now_ms();
  for (const MeetingItem &m : list) {
    int64_t to_start = m.start - now;
    if (to_start <= 0 || to_start > WARN_S * 1000LL || warned.count(m.id)) continue;
    warned.insert(m.id);
    if (night_now()) continue;  // night mode: no buzz, no banner
    banner_show_app(&app_meetings, L("Call in 2 min · ", "Дзвінок через 2 хв · ") + m.title);
    haptic_pattern(HAPTIC_NEEDS_YOU);
  }
}

bool meetings_soon()
{
  int64_t now = now_ms();
  for (const MeetingItem &m : list) {
    int64_t to_start = m.start - now;
    if (to_start <= WARN_S * 1000LL && to_start > -BELL_AFTER_S * 1000LL && m.id != bell_off) return true;
  }
  return false;
}

void meetings_bell_off()
{
  int64_t now = now_ms();
  for (const MeetingItem &m : list) {
    if (m.start - now <= WARN_S * 1000LL && m.start - now > -BELL_AFTER_S * 1000LL) bell_off = m.id;
  }
}

static void send(const char *action)
{
  if (list.empty()) return;
  JsonDocument cmd;
  cmd["cmd"] = "meeting";
  cmd["action"] = action;
  cmd["id"] = list[sel].id;
  push_command(cmd);
}

static void tap()
{
  if (list.empty()) return haptic_buzz();
  send("join");
  bell_off = list[sel].id;
  haptic_click(2);
  set_text(hint_label, list[sel].link ? L("joining on the Mac…", "приєднуюсь на Маку…") : L("opened in Calendar", "відкрито в Календарі"));
}

static void hold()
{
  if (list.empty()) return haptic_buzz();
  send("show");
  haptic_click();
  set_text(hint_label, L("opened in Calendar", "відкрито в Календарі"));
}

static void turn(int step)
{
  if (list.size() < 2) return;
  int next = constrain(sel + step, 0, (int)list.size() - 1);  // no wrap: the end of the day is felt
  if (next == sel) return;
  sel = next;
  haptic_tick();
  paint();
}

void meetings_tick()
{
  take();
  warn();
  if (!page || lv_obj_has_flag(page, LV_OBJ_FLAG_HIDDEN)) return;
  static uint32_t last = 0;
  if (millis() - last < 1000) return;  // the countdown moves a minute at a time; once a second is plenty
  last = millis();
  paint();
}

static String subtitle()
{
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  bool has = shared.meetings_loaded;
  MeetingItem next;
  bool any = !shared.meetings.empty();
  if (any) next = shared.meetings[0];
  xSemaphoreGive(shared_mux);
  if (!has) return L("your next call", "твій наступний дзвінок");
  if (!any) return L("no more today", "сьогодні більше немає");
  int64_t to_start = next.start - now_ms();
  return (to_start <= 0 ? String(L("now", "зараз")) : L("in ", "через ") + span(to_start)) + " · " + next.title;
}

static void show()
{
  lv_obj_clear_flag(page, LV_OBJ_FLAG_HIDDEN);
  lv_obj_move_foreground(page);
  sel = 0;
  paint();
}

static void hide() { lv_obj_add_flag(page, LV_OBJ_FLAG_HIDDEN); }

String meetings_report()  // no titles: meetings are private
{
  String out = String("n=") + list.size() + " sel=" + sel + " loaded=" + loaded + " soon=" + meetings_soon();
  if (!list.empty()) out += " | " + String(lv_label_get_text(when_label)) + " | " + lv_label_get_text(time_label);
  return out;
}

void meetings_create()
{
  page = lv_obj_create(lv_scr_act());
  lv_obj_set_size(page, 360, 360);
  lv_obj_center(page);
  lv_obj_set_style_bg_color(page, lv_color_hex(C_BG), 0);
  lv_obj_set_style_border_width(page, 0, 0);
  lv_obj_set_style_radius(page, 0, 0);
  lv_obj_set_style_pad_all(page, 0, 0);
  lv_obj_clear_flag(page, (lv_obj_flag_t)(LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE));
  lv_obj_add_flag(page, LV_OBJ_FLAG_HIDDEN);

  arc = lv_arc_create(page);
  lv_obj_set_size(arc, 340, 340);
  lv_obj_center(arc);
  lv_arc_set_rotation(arc, 270);
  lv_arc_set_bg_angles(arc, 0, 360);
  lv_arc_set_range(arc, 0, 1000);
  lv_arc_set_mode(arc, LV_ARC_MODE_REVERSE);  // it empties clockwise toward 12 o'clock as the start nears
  lv_obj_remove_style(arc, NULL, LV_PART_KNOB);
  lv_obj_clear_flag(arc, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_set_style_arc_width(arc, 8, LV_PART_MAIN);
  lv_obj_set_style_arc_color(arc, lv_color_hex(0x17181C), LV_PART_MAIN);
  lv_obj_set_style_arc_width(arc, 8, LV_PART_INDICATOR);
  lv_obj_set_style_arc_rounded(arc, true, LV_PART_INDICATOR);

  when_label = make_label(page, &deck_bold_16, C_WORKING, -78, 240);
  lv_obj_set_style_text_letter_space(when_label, 1, 0);
  title_label = make_label(page, &deck_bold_30, C_INK, -24, 260);
  lv_label_set_long_mode(title_label, LV_LABEL_LONG_DOT);  // one line: the title is the goal's name, not a text
  time_label = make_label(page, &deck_16, C_DETAIL, 22, 240);
  cal_label = make_label(page, &deck_14, C_MUTED, 48, 220);
  hint_label = make_label(page, &deck_14, C_MUTED, 96, 220);
  more_label = make_label(page, &deck_14, C_MUTED, 124, 120);
  paint();
}

const App app_meetings = {"Meetings", LV_SYMBOL_BELL, 0xFFB454, show, hide, subtitle, turn, tap, hold, nullptr};
