#include "lcd_bsp.h"
#include "cst816.h"
#include "lcd_bl_pwm_bsp.h"
#include "lcd_config.h"
#include "deck.h"
#include <esp_system.h>
#include <esp_core_dump.h>
#include <esp_app_desc.h>
#include <esp_ota_ops.h>

// Why the knob restarted, for the Mac's log (2026-11-15: it rebooted over and over off USB, where nothing reads the
// serial port). RTC memory survives a soft reset, a panic, a watchdog and a brownout, not a power cut.
RTC_NOINIT_ATTR static uint32_t rtc_magic, rtc_boots, rtc_uptime_s;
// The slowest UI pass (lv_timer_handler) of this run and the app on screen then: a long one points at the hang.
RTC_NOINIT_ATTR static uint32_t rtc_slowest_ms;
RTC_NOINIT_ATTR static char rtc_slowest_where[16];

extern "C" void ui_frame_time(uint32_t ms)
{
  if (ms <= rtc_slowest_ms) return;
  rtc_slowest_ms = ms;
  const App *app = hub_current();
  strncpy(rtc_slowest_where, buddy_is_shown() ? "screensaver" : app ? app->name : "hub", sizeof(rtc_slowest_where) - 1);
  rtc_slowest_where[sizeof(rtc_slowest_where) - 1] = 0;
}
String boot_note;
String crash_note;  // "crash: TASK WATCHDOG · task loopTask · pc 0x… · bt 0x… 0x… · elf 1a2b3c4d" — empty after a clean start

// After a crash: where it happened, from the core dump in flash (the task, the PC, the backtrace, the ELF's sha so the
// Mac can turn the addresses into function names with the matching build). The dump is erased once read: the next
// crash writes a fresh one. A brownout or a watchdog without a dump still gets its reason line.
static void read_crash(esp_reset_reason_t reason, const char *name)
{
  bool crashed = reason == ESP_RST_PANIC || reason == ESP_RST_INT_WDT || reason == ESP_RST_TASK_WDT ||
                 reason == ESP_RST_WDT || reason == ESP_RST_BROWNOUT;
  if (!crashed) return;
  crash_note = String("crash: ") + name;
  static esp_core_dump_summary_t summary;  // ~200 bytes: not on the setup stack
  if (esp_core_dump_image_check() == ESP_OK && esp_core_dump_get_summary(&summary) == ESP_OK) {
    char pc[16];
    snprintf(pc, sizeof pc, "0x%08lx", (unsigned long)summary.exc_pc);
    crash_note += String(" · task ") + summary.exc_task + " · pc " + pc + " · bt";
    for (uint32_t i = 0; i < summary.exc_bt_info.depth && i < 8; i++) {
      snprintf(pc, sizeof pc, " 0x%08lx", (unsigned long)summary.exc_bt_info.bt[i]);
      crash_note += pc;
    }
    if (summary.exc_bt_info.corrupted) crash_note += " (corrupted)";
    crash_note += String(" · elf ") + String((const char *)summary.app_elf_sha256).substring(0, 8);
    esp_core_dump_image_erase();
  } else {
    char sha[9];
    esp_app_get_elf_sha256(sha, sizeof sha);
    crash_note += String(" · no core dump · elf ") + sha;
  }
}

static const char *reason_name(esp_reset_reason_t r)
{
  switch (r) {
    case ESP_RST_POWERON: return "power on";
    case ESP_RST_SW: return "software restart";
    case ESP_RST_PANIC: return "PANIC (crash)";
    case ESP_RST_INT_WDT: return "INTERRUPT WATCHDOG";
    case ESP_RST_TASK_WDT: return "TASK WATCHDOG";
    case ESP_RST_WDT: return "WATCHDOG";
    case ESP_RST_BROWNOUT: return "BROWNOUT (power dipped)";
    case ESP_RST_DEEPSLEEP: return "deep sleep";
    case ESP_RST_USB: return "USB reset";
    case ESP_RST_EXT: return "reset pin";
    default: return "unknown";
  }
}

String ui_slowest_note() { return String(rtc_slowest_ms) + " ms in " + rtc_slowest_where; }

void setup()
{
  esp_reset_reason_t reason = esp_reset_reason();
  if (rtc_magic != 0x4B4E4F42 || reason == ESP_RST_POWERON) {
    rtc_magic = 0x4B4E4F42, rtc_boots = 0, rtc_uptime_s = 0, rtc_slowest_ms = 0;
    rtc_slowest_where[0] = 0;
  }
  uint32_t prev_up = rtc_uptime_s, prev_slowest = rtc_slowest_ms;
  String prev_where = rtc_slowest_where;
  rtc_slowest_ms = 0;
  rtc_boots++;
  rtc_uptime_s = 0;
  char elf[9];
  esp_app_get_elf_sha256(elf, sizeof elf);  // the build: build.sh ota waits for this sha after an update
  const esp_partition_t *running = esp_ota_get_running_partition();
  boot_note = "boot #" + String(rtc_boots) + " fw " + elf + " " + (running ? running->label : "?") + ": " + reason_name(reason) +
              (rtc_boots > 1 ? " after " + String(prev_up) + " s up · slowest UI pass " + String(prev_slowest) + " ms in " +
                                   prev_where : "");
  read_crash(reason, reason_name(reason));
  Serial.setRxBufferSize(32768);  // a relay state line is several KB
  Serial.begin(115200);
  Serial.setTxTimeoutMs(0);  // no reader on the USB port (a charger, a closed relay): logs drop, nothing waits
  heap_caps_malloc_extmem_enable(32);  // Strings and JSON go to PSRAM: internal RAM is short with BLE on (2026-12-08: at 256 the relay's small strings took internal RAM from 70 KB to 7 KB, and the mic found no DMA memory)
  time(nullptr);  // creates newlib's time lock now: lazily, later, it needs internal RAM that BLE has taken
  Touch_Init();
  lcd_lvgl_Init();
  lcd_bl_pwm_bsp_init(LCD_PWM_MODE_255);
  settings_apply();  // brightness and sound level from NVS
  device_key_init();  // the knob's own key for signed Wi-Fi requests (made on the first boot)
  Serial.println(boot_note);
  if (crash_note.length()) Serial.println(crash_note);
  Serial.printf("Clawd: up · internal heap %u (largest %u) · psram %u\n",
                heap_caps_get_free_size(MALLOC_CAP_INTERNAL), heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
}

void loop()
{
  delay(1000);
  rtc_uptime_s = millis() / 1000;  // the last second alive, read by the next boot
}
