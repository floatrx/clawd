// The agent page, as Apex's AgentView: the full last message, the Next variants with ticks (the first one, the
// recommendation, ticked from the start), one Send for the ticked ones, or the pending question's options.
// Send and an answer go at once (no undo countdown); afterwards the knob goes back to the main page, turned to
// the next waiting agent. No variants while the agent works — they belong to its previous turn.
// A question with several questions or multi-select is answered a step at a time (user, 2026-11-14: «вибрати
// запропоновані в Orca варіанти … безпосередньо через шайбу»): ticks per question, Next, then one Answer.
#include "deck.h"
#include "motion.h"
#include <set>

static lv_obj_t *page, *title, *meta, *state, *body, *message;
static std::vector<lv_obj_t *> rows;  // focusable rows in body order
static std::vector<int> row_kind;     // ROW_* below
static std::vector<int> row_index;    // the variant / option index

enum { ROW_VARIANT, ROW_SEND, ROW_OPTION, ROW_PICK, ROW_STEP, ROW_ORCA };
// Orca 1.4.321 takes an answer to an agent's question only from Orca desktop or a paired phone. The bridge answers
// anyway without posing as one (agent.cjs answer): on Orca's refusal it stops the turn and sends the picked labels as
// a plain message (user, 2026-12-24: the knob must answer while the Mac is out of reach). false = the question and
// its options as text plus one "Answer in Orca" button.
static constexpr bool ORCA_TAKES_ANSWERS = true;
static bool opened_in_orca = false;  // the button was tapped for this question: its label says to answer there

static String agent_id, agent_bucket, agent_worktree;
static AgentDetail page_detail;
static uint32_t seen_version = 0;
static String signature;           // what the rows were built from: rebuild only when it changes
static std::set<String> ticked;    // ticked variants, by text: survive a refresh of the same list
static int focus = -1;             // -1: the message
static lv_obj_t *pressed = nullptr;  // the row shrunk under the finger
static bool loaded = false;
static int step = 0;                         // the question on screen, in a group
static std::vector<std::set<String>> picks;  // per question: the option ids picked

static bool group_mode()
{
  const AgentDetail &d = page_detail;
  if (!ORCA_TAKES_ANSWERS || !d.has_question || !d.group_answerable || d.questions.empty()) return false;
  return d.questions.size() > 1 || d.questions[0].multi;  // one single-select question keeps the one-tap rows
}

static String compose()
{
  std::vector<String> chosen;
  for (const String &v : page_detail.next) {
    if (ticked.count(v)) chosen.push_back(v);
  }
  if (chosen.empty()) return "";
  if (chosen.size() == 1) return chosen[0];
  String text;
  for (size_t i = 0; i < chosen.size(); i++) text += (i ? "\n" : "") + String(i + 1) + ". " + chosen[i];
  return text;
}

static void style_row(lv_obj_t *row, bool focused, bool filled)
{
  lv_obj_set_style_border_color(row, lv_color_hex(focused ? C_INK : 0x2C2D31), 0);
  lv_obj_set_style_bg_color(row, lv_color_hex(filled ? 0x1C3A2A : 0x141518), 0);
}

static void paint()
{
  for (size_t i = 0; i < rows.size(); i++) {
    bool filled = row_kind[i] == ROW_VARIANT && ticked.count(page_detail.next[row_index[i]]);
    if (row_kind[i] == ROW_SEND) filled = compose().length() > 0;
    if (row_kind[i] == ROW_PICK) filled = picks[step].count(page_detail.questions[step].options[row_index[i]].id);
    if (row_kind[i] == ROW_STEP) filled = !picks[step].empty();
    style_row(rows[i], (int)i == focus, filled);
    if (row_kind[i] == ROW_VARIANT || row_kind[i] == ROW_PICK) {
      lv_obj_t *mark = lv_obj_get_child(rows[i], 0);
      lv_label_set_text(mark, filled ? LV_SYMBOL_OK : "");
    }
  }
  if (focus >= 0 && focus < (int)rows.size()) lv_obj_scroll_to_view(rows[focus], LV_ANIM_ON);
  else lv_obj_scroll_to_y(body, 0, LV_ANIM_ON);
}

static lv_obj_t *add_row(const String &text, int kind, int index)
{
  lv_obj_t *row = lv_obj_create(body);
  lv_obj_set_width(row, 236);
  lv_obj_set_height(row, LV_SIZE_CONTENT);
  lv_obj_set_style_radius(row, 12, 0);
  lv_obj_set_style_border_width(row, 2, 0);
  // Thumb-sized (user, 2026-11-14: Send was too low for a thumb): options ≥ 50 px, Send ≥ 60 px.
  lv_obj_set_style_pad_all(row, 8, 0);
  bool button = kind == ROW_SEND || kind == ROW_STEP || kind == ROW_ORCA, ticks = kind == ROW_VARIANT || kind == ROW_PICK;
  lv_obj_set_style_pad_ver(row, button ? 18 : 14, 0);
  lv_obj_set_style_min_height(row, button ? 60 : 50, 0);
  lv_obj_set_style_pad_left(row, ticks ? 28 : 10, 0);
  lv_obj_clear_flag(row, (lv_obj_flag_t)(LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE));
  if (ticks) {
    lv_obj_t *mark = lv_label_create(row);  // child 0: the tick
    lv_obj_set_style_text_font(mark, &lv_font_montserrat_20, 0);  // built-in: carries LV_SYMBOL_OK
    lv_obj_set_style_text_color(mark, lv_color_hex(C_DONE), 0);
    lv_obj_align(mark, LV_ALIGN_LEFT_MID, -22, 0);
    lv_label_set_text(mark, "");
  }
  lv_obj_t *label = lv_label_create(row);
  lv_obj_set_width(label, ticks ? 196 : 214);
  lv_label_set_long_mode(label, LV_LABEL_LONG_WRAP);
  lv_obj_set_style_text_font(label, button ? &deck_bold_16 : &deck_14, 0);
  lv_obj_set_style_text_color(label, lv_color_hex(button ? C_DONE : C_INK), 0);
  lv_obj_set_style_text_align(label, button ? LV_TEXT_ALIGN_CENTER : LV_TEXT_ALIGN_LEFT, 0);
  lv_label_set_text(label, text.c_str());
  rows.push_back(row);
  row_kind.push_back(kind);
  row_index.push_back(index);
  return row;
}

static lv_obj_t *status_line;  // "Working…" under the message: a spinner and grey text, not focusable

static void add_status(const char *text)
{
  status_line = lv_obj_create(body);
  lv_obj_set_size(status_line, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
  lv_obj_set_style_bg_opa(status_line, LV_OPA_TRANSP, 0);
  lv_obj_set_style_border_width(status_line, 0, 0);
  lv_obj_set_style_pad_all(status_line, 0, 0);
  lv_obj_set_style_pad_ver(status_line, 14, 0);  // air above and below it (user, 2026-11-14)
  lv_obj_set_style_pad_column(status_line, 8, 0);
  lv_obj_set_flex_flow(status_line, LV_FLEX_FLOW_ROW);
  lv_obj_set_flex_align(status_line, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
  lv_obj_clear_flag(status_line, (lv_obj_flag_t)(LV_OBJ_FLAG_CLICKABLE | LV_OBJ_FLAG_SCROLLABLE));
  lv_obj_t *spin = lv_spinner_create(status_line, 1000, 60);
  lv_obj_set_size(spin, 16, 16);
  lv_obj_set_style_arc_width(spin, 2, LV_PART_MAIN);
  lv_obj_set_style_arc_width(spin, 2, LV_PART_INDICATOR);
  lv_obj_set_style_arc_color(spin, lv_color_hex(0x2C2D31), LV_PART_MAIN);
  lv_obj_set_style_arc_color(spin, lv_color_hex(C_MUTED), LV_PART_INDICATOR);
  lv_obj_clear_flag(spin, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_t *label = lv_label_create(status_line);
  lv_obj_set_style_text_font(label, &deck_14, 0);
  lv_obj_set_style_text_color(label, lv_color_hex(C_MUTED), 0);
  lv_label_set_text(label, text);
}

static std::vector<lv_obj_t *> notes;  // plain grey lines: a question's options to read, not focusable

static void add_note(const String &text, uint32_t color = C_DETAIL)
{
  lv_obj_t *label = lv_label_create(body);
  lv_obj_set_width(label, 236);
  lv_label_set_long_mode(label, LV_LABEL_LONG_WRAP);
  lv_obj_set_style_text_font(label, &deck_14, 0);
  lv_obj_set_style_text_color(label, lv_color_hex(color), 0);
  lv_obj_set_style_pad_ver(label, 3, 0);
  lv_label_set_text(label, text.c_str());
  notes.push_back(label);
}

static void rebuild()
{
  for (lv_obj_t *row : rows) lv_obj_del(row);
  rows.clear();
  for (lv_obj_t *note : notes) lv_obj_del(note);
  notes.clear();
  if (status_line) lv_obj_del(status_line), status_line = nullptr;
  row_kind.clear();
  row_index.clear();

  String text;
  bool group = loaded && group_mode();
  if (group) {
    const Question &q = page_detail.questions[step];
    String head = page_detail.questions.size() > 1 ? String(step + 1) + "/" + String(page_detail.questions.size()) : "";
    if (q.header.length()) head += String(head.length() ? " · " : "") + q.header;
    if (q.multi) head += String(head.length() ? " · " : "") + "pick any";
    text = (head.length() ? head + "\n" : "") + q.text;
  } else if (!loaded) text = "loading…";
  else if (page_detail.has_question && !ORCA_TAKES_ANSWERS && page_detail.questions.size() > 1) text = page_detail.message;
  else if (page_detail.has_question) text = page_detail.question.length() ? page_detail.question : page_detail.message;
  else text = page_detail.message.length() ? page_detail.message : "(no message)";
  lv_label_set_text(message, text.c_str());

  bool working = agent_bucket == "working" || page_detail.bucket == "working";
  if (group) {
    const Question &q = page_detail.questions[step];
    for (size_t i = 0; i < q.options.size(); i++) add_row(q.options[i].label, ROW_PICK, i);
    add_row(step + 1 < (int)page_detail.questions.size() ? "Next" : "Answer", ROW_STEP, 0);
  } else if (loaded && page_detail.has_question && !ORCA_TAKES_ANSWERS) {
    bool several = page_detail.questions.size() > 1;  // each question over its own options: one list read as one question
    for (const Question &q : page_detail.questions) {  // the choices to read; the answer is given in Orca
      if (several) add_note(q.text, C_INK);
      for (const QuestionOption &o : q.options) add_note("• " + o.label);
    }
    if (page_detail.questions.empty()) {
      for (const QuestionOption &o : page_detail.options) add_note("• " + o.label);
    }
    add_row(opened_in_orca ? L("Opened · answer in Orca", "Відкрито · відповідай в Orca") : L("Answer in Orca →", "Відповісти в Orca →"), ROW_ORCA, 0);
  } else if (loaded && page_detail.has_question) {
    if (page_detail.answerable) {
      for (size_t i = 0; i < page_detail.options.size(); i++) add_row(page_detail.options[i].label, ROW_OPTION, i);
    } else {
      add_row(opened_in_orca ? L("Opened · answer in Orca", "Відкрито · відповідай в Orca") : L("Answer in Orca →", "Відповісти в Orca →"), ROW_ORCA, 0);  // free text only
    }
  } else if (loaded && working) {
    add_status(L("Working…", "Працює…"));  // plain grey with a spinner, not a row: nothing to pick (user, 2026-11-14)
  } else if (loaded && !page_detail.next.empty()) {
    for (size_t i = 0; i < page_detail.next.size(); i++) add_row((i == 0 ? "• " : "") + page_detail.next[i], ROW_VARIANT, i);
    add_row("Send", ROW_SEND, 0);
  }
  // Apex opens the page scrolled to the ticks: focus the first actionable row.
  focus = rows.empty() ? -1 : 0;
  if (!rows.empty() && row_kind[0] == ROW_ORCA) focus = -1;  // a question opens at its text; the crown or a finger reaches the button
  paint();
}

static void take_detail()
{
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  bool fresh = shared.detail_version != seen_version && shared.detail.id == agent_id;
  if (fresh) {
    seen_version = shared.detail_version;
    page_detail = shared.detail;
  }
  xSemaphoreGive(shared_mux);
  if (!fresh) return;
  loaded = true;
  String sig = page_detail.bucket + "|" + page_detail.message + "|" + page_detail.item_id + "|" + String(page_detail.revision);
  for (const String &v : page_detail.next) sig += "|" + v;
  if (sig == signature) return;
  bool same_variants = signature.length() && page_detail.next.size() && ticked.size();
  bool same_question = picks.size() == page_detail.questions.size() && signature.length() &&
                       signature.indexOf("|" + page_detail.item_id + "|" + String(page_detail.revision)) >= 0;
  signature = sig;
  if (!same_question) {  // a new question: start at its first step, nothing picked
    step = 0;
    picks.assign(page_detail.questions.size(), std::set<String>());
  }
  if (!same_variants) {
    ticked.clear();
    if (!page_detail.next.empty()) ticked.insert(page_detail.next[0]);  // the recommendation, ticked from the start
  }
  rebuild();
}

String agent_page_debug()
{
  String out = "agent=" + agent_id.substring(0, 48) + " loaded=" + String(loaded) + " rows=" + String(rows.size()) +
               " focus=" + String(focus) + " ticked=" + String(ticked.size()) + " next=" + String(page_detail.next.size()) +
               " question=" + String(page_detail.has_question) + " scroll=" + String(lv_obj_get_scroll_y(body)) + "/" +
               String(lv_obj_get_scroll_y(body) + lv_obj_get_scroll_bottom(body));
  return out;
}

void agent_page_tick()
{
  if (agent_page_is_open()) take_detail();
}

void agent_page_open(const Worktree &w, const Agent &a)
{
  agent_id = a.id;
  agent_bucket = a.bucket;
  agent_worktree = w.id;
  opened_in_orca = false;
  loaded = false;
  signature = "";
  ticked.clear();
  picks.clear();
  step = 0;
  set_text(title, ui_title(w));
  set_text(meta, ui_meta(w, &a));
  set_text(state, a.bucket == "attention" ? L("NEEDS YOU", "ЧЕКАЄ НА ТЕБЕ") : a.bucket == "working" ? L("WORKING", "ПРАЦЮЄ") : a.bucket == "done" ? L("DONE", "ГОТОВО") : L("IDLE", "ПРОСТОЮЄ"));
  lv_obj_set_style_text_color(state, lv_color_hex(color_of(a.bucket)), 0);
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  shared.want_detail = a.id;
  xSemaphoreGive(shared_mux);
  rebuild();
  lv_obj_clear_flag(page, LV_OBJ_FLAG_HIDDEN);
  lv_obj_move_foreground(page);
}

void agent_page_close()
{
  if (!page) return;
  lv_obj_add_flag(page, LV_OBJ_FLAG_HIDDEN);
  xSemaphoreTake(shared_mux, portMAX_DELAY);
  shared.want_detail = "";
  xSemaphoreGive(shared_mux);
}

bool agent_page_is_open() { return page && !lv_obj_has_flag(page, LV_OBJ_FLAG_HIDDEN); }

void agent_page_turn(int step)
{
  // Nothing to pick (the agent works, or no variants): the crown scrolls the message itself. It used to land on a
  // "Working…" row, and that row's scroll_to_view was what scrolled a long message.
  if (rows.empty()) {
    lv_coord_t room = step > 0 ? lv_obj_get_scroll_bottom(body) : lv_obj_get_scroll_top(body);
    if (room <= 0) return;  // at the end: no tick, so the crown says there is nothing more
    lv_obj_scroll_by_bounded(body, 0, -step * 48, LV_ANIM_ON);
    haptic_tick();
    return;
  }
  int next = focus + step;
  if (next < -1 || next >= (int)rows.size()) return;
  int was = focus;
  focus = next;
  haptic_tick();
  paint();
  // The ring arrives with a small glide from the side the crown came (the scroll itself is animated by LVGL).
  if (focus >= 0 && focus != was) list_glide(&rows[focus], 1, step > 0 ? 8 : -8);
}

// A finger on a row: the row a tap would act on gives under it and springs back on release (motion.h).
void agent_page_press(bool down)
{
  if (!down) {
    for (lv_obj_t *row : rows)
      if (row == pressed) press_scale(row, false);  // a refresh may have rebuilt the rows meanwhile
    pressed = nullptr;
    return;
  }
  lv_indev_t *indev = lv_indev_get_act();
  if (!indev) return;
  lv_point_t p;
  lv_indev_get_point(indev, &p);
  for (lv_obj_t *row : rows) {
    lv_area_t r;
    lv_obj_get_coords(row, &r);
    if (p.x >= r.x1 && p.x <= r.x2 && p.y >= r.y1 && p.y <= r.y2) {
      press_scale(pressed = row, true);
      return;
    }
  }
}

void agent_page_tap()
{
  // The row under the finger wins (user via the Knob session, 2026-12-23: the finger did not always hit the option it
  // was on — the tap acted on the crown's row). Off every row, or a tap with no point (T test channel): the crown's row.
  lv_indev_t *indev = lv_indev_get_act();
  if (indev) {
    lv_point_t p;
    lv_indev_get_point(indev, &p);
    for (size_t i = 0; i < rows.size(); i++) {
      lv_area_t r;
      lv_obj_get_coords(rows[i], &r);
      if (p.x >= r.x1 && p.x <= r.x2 && p.y >= r.y1 && p.y <= r.y2) {
        focus = i;
        paint();
        break;
      }
    }
  }
  if (focus < 0 && rows.size() == 1 && row_kind[0] == ROW_ORCA) focus = 0;  // the page's one button: a tap anywhere opens Orca
  if (focus < 0 || focus >= (int)rows.size()) return;
  int kind = row_kind[focus], index = row_index[focus];
  if (kind == ROW_VARIANT) {
    const String &v = page_detail.next[index];
    if (ticked.count(v)) ticked.erase(v);
    else ticked.insert(v);
    haptic_click();
    paint();
  } else if (kind == ROW_ORCA) {  // Orca shows this agent, as the main page's tap does (go + enter)
    push_simple("go", agent_worktree, agent_id);
    push_simple("enter");
    opened_in_orca = true;
    haptic_click(2);
    rebuild();
  } else if (kind == ROW_SEND) {
    String text = compose();
    if (!text.length()) {
      haptic_buzz(1);
      return;
    }
    JsonDocument cmd;
    cmd["cmd"] = "say";
    cmd["id"] = agent_id;
    cmd["text"] = text;
    push_command(cmd);
    haptic_click(2);
    ui_after_send(agent_id, text);
  } else if (kind == ROW_PICK) {
    const Question &q = page_detail.questions[step];
    const String &id = q.options[index].id;
    if (q.multi) {
      if (picks[step].count(id)) picks[step].erase(id);
      else picks[step].insert(id);
      haptic_click();
      paint();
      return;
    }
    picks[step] = {id};  // single-select: the pick, then straight on (to Answer on the last question)
    haptic_click();
    focus = rows.size() - 1;
    paint();
  } else if (kind == ROW_STEP) {
    if (picks[step].empty()) {
      haptic_buzz(1);
      return;
    }
    if (step + 1 < (int)page_detail.questions.size()) {
      step++;
      haptic_click();
      rebuild();
      return;
    }
    JsonDocument cmd;  // every question answered: one answer for the group
    cmd["cmd"] = "answer";
    cmd["id"] = agent_id;
    cmd["itemId"] = page_detail.item_id;
    cmd["revision"] = page_detail.revision;
    JsonArray answers = cmd["answers"].to<JsonArray>();
    String said;
    for (size_t k = 0; k < page_detail.questions.size(); k++) {
      const Question &q = page_detail.questions[k];
      JsonObject a = answers.add<JsonObject>();
      a["questionId"] = q.id;
      JsonArray ids = a["optionIds"].to<JsonArray>();
      for (const QuestionOption &o : q.options) {  // in the options' order, not the tap order
        if (!picks[k].count(o.id)) continue;
        ids.add(o.id);
        said += String(said.length() ? ", " : "") + o.label;
      }
    }
    push_command(cmd);
    haptic_click(2);
    ui_after_send(agent_id, said);
  } else if (kind == ROW_OPTION && index >= 0) {
    JsonDocument cmd;
    cmd["cmd"] = "answer";
    cmd["id"] = agent_id;
    cmd["itemId"] = page_detail.item_id;
    cmd["revision"] = page_detail.revision;
    cmd["optionId"] = page_detail.options[index].id;
    push_command(cmd);
    haptic_click(2);
    ui_after_send(agent_id, page_detail.options[index].label);
  }
}

void agent_page_create()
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

  state = make_label(page, &deck_bold_16, C_IDLE, -132, 160);
  lv_obj_set_style_text_letter_space(state, 2, 0);
  title = make_label(page, &deck_bold_16, C_INK, -110, 220);
  meta = make_label(page, &deck_14, C_MUTED, -90, 230);

  // The scrolling body: the message, then the rows. Narrower than the screen: the corners are round.
  body = lv_obj_create(page);
  lv_obj_set_size(body, 256, 236);
  lv_obj_align(body, LV_ALIGN_CENTER, 0, 46);
  lv_obj_set_style_bg_opa(body, LV_OPA_TRANSP, 0);
  lv_obj_set_style_border_width(body, 0, 0);
  lv_obj_set_style_pad_all(body, 0, 0);
  lv_obj_set_style_pad_row(body, 14, 0);  // room between the rows for a thumb
  lv_obj_set_style_pad_bottom(body, 44, 0);  // the last line clears the round bottom edge (it clipped "Working…")
  lv_obj_set_flex_flow(body, LV_FLEX_FLOW_COLUMN);
  lv_obj_set_flex_align(body, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
  lv_obj_set_scrollbar_mode(body, LV_SCROLLBAR_MODE_OFF);
  lv_obj_clear_flag(body, LV_OBJ_FLAG_CLICKABLE);
  lv_obj_add_flag(body, LV_OBJ_FLAG_GESTURE_BUBBLE);

  message = lv_label_create(body);
  lv_obj_set_width(message, 240);
  lv_label_set_long_mode(message, LV_LABEL_LONG_WRAP);
  lv_obj_set_style_text_font(message, &deck_14, 0);
  lv_obj_set_style_text_color(message, lv_color_hex(C_DETAIL), 0);
  lv_label_set_text(message, "");
}
