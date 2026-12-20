// Display page: the backlight level (a slider and presets), night dimming (a lower
// level between two times of day) and a button that turns the screen off until the
// next touch; on a Pi with a sound hat, a button opens the sound panel (ui_sound.c).
// Everything is saved to NVS and works without the computer. Always in
// the navigation bar, so the screen can be dimmed at any time.
//
// Night dimming only lowers the level while the screen is on; when the computer
// sleeps, the screen still goes dark or shows the clock as set on the computer.
#include <stdio.h>
#include <time.h>

#include "display.h"
#include "esp_system.h"
#include "icons.h"
#include "nvs.h"
#include "ui_internal.h"

#define MIN_PCT 5
#define STEP_MIN 30     // night start/end move in half hours
#define STEP_PCT 5
static const int PRESETS[] = {10, 25, 50, 75, 100};
#define N_PRESETS ((int)(sizeof(PRESETS) / sizeof(PRESETS[0])))

static int s_day = 100;                       // level outside the night window
static bool s_night_on = false;
static int s_night_start = 22 * 60, s_night_end = 7 * 60;   // minutes after midnight
static int s_night_pct = 10;
static int s_applied = -1;                    // level last sent to the backlight

static lv_obj_t *s_slider, *s_value, *s_status, *s_preset[N_PRESETS];
static lv_obj_t *s_switch, *s_start_lbl, *s_end_lbl, *s_level_lbl, *s_night_rows;

// ---- settings ----------------------------------------------------------------

static void load(void)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READONLY, &h) != ESP_OK) return;
    uint8_t v8;
    uint16_t v16;
    if (nvs_get_u8(h, "bright", &v8) == ESP_OK && v8 >= MIN_PCT && v8 <= 100) s_day = v8;
    if (nvs_get_u8(h, "ndim_on", &v8) == ESP_OK) s_night_on = v8 != 0;
    if (nvs_get_u8(h, "ndim_pct", &v8) == ESP_OK && v8 >= MIN_PCT && v8 <= 100) s_night_pct = v8;
    if (nvs_get_u16(h, "ndim_s", &v16) == ESP_OK && v16 < 1440) s_night_start = v16;
    if (nvs_get_u16(h, "ndim_e", &v16) == ESP_OK && v16 < 1440) s_night_end = v16;
    nvs_close(h);
}

static void save(void)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_u8(h, "bright", (uint8_t)s_day);
    nvs_set_u8(h, "ndim_on", s_night_on);
    nvs_set_u8(h, "ndim_pct", (uint8_t)s_night_pct);
    nvs_set_u16(h, "ndim_s", (uint16_t)s_night_start);
    nvs_set_u16(h, "ndim_e", (uint16_t)s_night_end);
    nvs_commit(h);
    nvs_close(h);
}

static bool night_now(void)
{
    if (!s_night_on || s_night_start == s_night_end) return false;
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    if (tm.tm_year < 120) return false;   // clock not set yet
    int m = tm.tm_hour * 60 + tm.tm_min;
    return s_night_start < s_night_end ? (m >= s_night_start && m < s_night_end)
                                       : (m >= s_night_start || m < s_night_end);
}

bool display_quiet_now(void)
{
    return night_now();
}

// ---- showing and applying -----------------------------------------------------

static void fmt_min(char *buf, size_t n, int m)
{
    struct tm tm = {.tm_hour = m / 60, .tm_min = m % 60, .tm_year = 120, .tm_mday = 1};
    ui_fmt_clock(buf, n, mktime(&tm));
}

static void apply(void)
{
    bool night = night_now();
    int want = night ? s_night_pct : s_day;
    if (want != s_applied) {
        board_set_brightness(want);
        s_applied = want;
    }

    char buf[48];
    snprintf(buf, sizeof(buf), "%d%%", s_day);
    lv_label_set_text(s_value, buf);
    if (lv_slider_get_value(s_slider) != s_day) lv_slider_set_value(s_slider, s_day, LV_ANIM_OFF);
    for (int i = 0; i < N_PRESETS; i++) {
        bool sel = PRESETS[i] == s_day;
        lv_obj_set_style_border_color(s_preset[i], lv_color_hex(sel ? COL_ACCENT : COL_BORDER), 0);
        lv_obj_set_style_text_color(lv_obj_get_child(s_preset[i], 0), lv_color_hex(sel ? COL_TEXT : COL_MUTED), 0);
    }
    if (night) {
        snprintf(buf, sizeof(buf), "Night dimming now: %d%%", s_night_pct);
        lv_label_set_text(s_status, buf);
        lv_obj_remove_flag(s_status, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(s_status, LV_OBJ_FLAG_HIDDEN);
    }

    if (s_night_on) lv_obj_add_state(s_switch, LV_STATE_CHECKED);
    else lv_obj_remove_state(s_switch, LV_STATE_CHECKED);
    lv_obj_set_style_opa(s_night_rows, s_night_on ? LV_OPA_COVER : LV_OPA_40, 0);
    fmt_min(buf, sizeof(buf), s_night_start);
    lv_label_set_text(s_start_lbl, buf);
    fmt_min(buf, sizeof(buf), s_night_end);
    lv_label_set_text(s_end_lbl, buf);
    snprintf(buf, sizeof(buf), "%d%%", s_night_pct);
    lv_label_set_text(s_level_lbl, buf);
}

static void tick_cb(lv_timer_t *t)
{
    (void)t;
    apply();   // night window starts or ends
}

// ---- controls -------------------------------------------------------------------

static void slider_cb(lv_event_t *e)
{
    s_day = lv_slider_get_value(s_slider);
    apply();
    if (lv_event_get_code(e) == LV_EVENT_RELEASED) save();
}

static void preset_cb(lv_event_t *e)
{
    s_day = (int)(intptr_t)lv_event_get_user_data(e);
    apply();
    save();
}

static void rotate_cb(lv_event_t *e)
{
    (void)e;
    // Normal <-> upside down; the screen is set up again from scratch.
    uint16_t rot = board_rotation() == 180 ? 0 : 180;
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u16(h, "rotate", rot);
        nvs_commit(h);
        nvs_close(h);
    }
    esp_restart();
}

static void sound_cb(lv_event_t *e)
{
    (void)e;
    sound_panel_open();
}

static void off_cb(lv_event_t *e)
{
    (void)e;
    display_sleep_now();
}

static void switch_cb(lv_event_t *e)
{
    (void)e;
    s_night_on = lv_obj_has_state(s_switch, LV_STATE_CHECKED);
    apply();
    save();
}

enum { STEP_START, STEP_END, STEP_LEVEL };

static void step_cb(lv_event_t *e)
{
    int code = (int)(intptr_t)lv_event_get_user_data(e);
    int which = code / 2, dir = (code & 1) ? 1 : -1;
    if (!s_night_on) {   // a step on a dimmed row turns night dimming on
        s_night_on = true;
    }
    if (which == STEP_START) s_night_start = (s_night_start + dir * STEP_MIN + 1440) % 1440;
    else if (which == STEP_END) s_night_end = (s_night_end + dir * STEP_MIN + 1440) % 1440;
    else {
        s_night_pct += dir * STEP_PCT;
        if (s_night_pct < MIN_PCT) s_night_pct = MIN_PCT;
        if (s_night_pct > 100) s_night_pct = 100;
    }
    apply();
    save();
}

static lv_obj_t *pill(lv_obj_t *parent, int w, int h, const char *text, lv_event_cb_t cb, void *user)
{
    lv_obj_t *b = lv_button_create(parent);
    lv_obj_remove_style_all(b);
    lv_obj_set_size(b, w, h);
    lv_obj_set_style_radius(b, h / 2, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(COL_CARD_HI), 0);
    lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(COL_PRESSED), LV_STATE_PRESSED);
    lv_obj_set_style_border_color(b, lv_color_hex(COL_BORDER), 0);
    lv_obj_set_style_border_width(b, 2, 0);
    lv_obj_t *l = ui_label(b, g_font_20, COL_MUTED, text);
    lv_obj_center(l);
    lv_obj_add_event_cb(b, cb, LV_EVENT_CLICKED, user);
    return b;
}

// "FROM   (-) 22:00 (+)": a caption over a value with a button on each side.
static lv_obj_t *stepper(lv_obj_t *parent, int x, int w, const char *caption, int which)
{
    lv_obj_t *cap = ui_caption(parent, caption);
    lv_obj_set_pos(cap, x, 0);
    lv_obj_t *minus = ui_round_button(parent, 44, COL_CARD_HI, g_icon_24, ICON_REMOVE, step_cb,
                                      (void *)(intptr_t)(which * 2));
    lv_obj_set_pos(minus, x, 28);
    lv_obj_t *plus = ui_round_button(parent, 44, COL_CARD_HI, g_icon_24, ICON_ADD, step_cb,
                                     (void *)(intptr_t)(which * 2 + 1));
    lv_obj_set_pos(plus, x + w - 44, 28);
    lv_obj_t *val = ui_label(parent, g_font_24, COL_TEXT, "");
    lv_obj_set_width(val, w - 2 * 44);
    lv_obj_set_style_text_align(val, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_pos(val, x + 44, 36);
    return val;
}

void display_page_create(lv_obj_t *page)
{
    load();
    bool dimmable = board_has_brightness();
    int inner = CONTENT_W - 34;

    // ---- Brightness ----
    int top_h = CONTENT_H * 54 / 100;
    lv_obj_t *card = ui_card(page);
    lv_obj_set_size(card, CONTENT_W, top_h);
    lv_obj_set_pos(card, 0, 0);

    lv_obj_t *cap = ui_caption(card, "BRIGHTNESS");
    lv_obj_set_pos(cap, 0, 0);
    s_status = ui_label(card, g_font_16, COL_ACCENT, "");
    lv_obj_set_pos(s_status, 150, -2);
    lv_obj_t *off = ui_round_button(card, 44, COL_CARD_HI, g_icon_24, ICON_POWER_SETTINGS, off_cb, NULL);
    lv_obj_align(off, LV_ALIGN_TOP_RIGHT, 0, -8);
    int bx = -56;   // the next button to the left of the power button
    if (board_can_rotate()) {
        // Turn the picture (and touch) upside down, for a screen mounted the other way up.
        lv_obj_t *rot = ui_round_button(card, 44, COL_CARD_HI, g_icon_24, ICON_SCREEN_ROTATION, rotate_cb, NULL);
        lv_obj_align(rot, LV_ALIGN_TOP_RIGHT, bx, -8);
        bx -= 56;
    }
    if (board_has_sound()) {
        lv_obj_t *snd = ui_round_button(card, 44, COL_CARD_HI, g_icon_24, ICON_VOLUME_UP, sound_cb, NULL);
        lv_obj_align(snd, LV_ALIGN_TOP_RIGHT, bx, -8);
        bx -= 56;
    }
    int vx = bx - 4;
    s_value = ui_label(card, g_font_32, COL_TEXT, "");
    lv_obj_align(s_value, LV_ALIGN_TOP_RIGHT, vx, -6);

    int row_y = 62;
    lv_obj_t *lo = ui_label(card, g_icon_32, COL_MUTED, ICON_BRIGHTNESS_LOW);
    lv_obj_set_pos(lo, 0, row_y - 16);
    lv_obj_t *hi = ui_label(card, g_icon_32, COL_MUTED, ICON_BRIGHTNESS_HIGH);
    lv_obj_set_pos(hi, inner - 32, row_y - 16);
    s_slider = lv_slider_create(card);
    lv_obj_set_size(s_slider, inner - 2 * 56, 14);
    lv_obj_set_pos(s_slider, 56, row_y - 7);
    lv_slider_set_range(s_slider, MIN_PCT, 100);
    lv_obj_set_style_bg_color(s_slider, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_opa(s_slider, LV_OPA_COVER, LV_PART_MAIN);
    lv_obj_set_style_bg_color(s_slider, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR);
    lv_obj_set_style_bg_opa(s_slider, LV_OPA_COVER, LV_PART_INDICATOR);
    lv_obj_set_style_bg_color(s_slider, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_style_bg_opa(s_slider, LV_OPA_COVER, LV_PART_KNOB);
    lv_obj_set_style_pad_all(s_slider, 9, LV_PART_KNOB);
    lv_obj_set_ext_click_area(s_slider, 24);
    lv_obj_add_event_cb(s_slider, slider_cb, LV_EVENT_VALUE_CHANGED, NULL);
    lv_obj_add_event_cb(s_slider, slider_cb, LV_EVENT_RELEASED, NULL);

    int bw = (inner - (N_PRESETS - 1) * 12) / N_PRESETS;
    for (int i = 0; i < N_PRESETS; i++) {
        char buf[8];
        snprintf(buf, sizeof(buf), "%d%%", PRESETS[i]);
        s_preset[i] = pill(card, bw, 44, buf, preset_cb, (void *)(intptr_t)PRESETS[i]);
        lv_obj_align(s_preset[i], LV_ALIGN_BOTTOM_LEFT, i * (bw + 12), 0);
    }

    // ---- Night dimming ----
    lv_obj_t *night = ui_card(page);
    lv_obj_set_size(night, CONTENT_W, CONTENT_H - top_h - 14);
    lv_obj_set_pos(night, 0, top_h + 14);
    lv_obj_t *ncap = ui_caption(night, "NIGHT DIMMING");
    lv_obj_set_pos(ncap, 0, 0);
    lv_obj_t *nsub = ui_label(night, g_font_14, COL_DIM, "while the screen is on");
    lv_obj_set_pos(nsub, 170, 1);
    s_switch = lv_switch_create(night);
    lv_obj_set_size(s_switch, 64, 34);
    lv_obj_align(s_switch, LV_ALIGN_TOP_RIGHT, 0, -8);
    lv_obj_set_style_bg_color(s_switch, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_color(s_switch, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR | LV_STATE_CHECKED);
    lv_obj_set_style_bg_color(s_switch, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_ext_click_area(s_switch, 12);
    lv_obj_add_event_cb(s_switch, switch_cb, LV_EVENT_VALUE_CHANGED, NULL);

    s_night_rows = lv_obj_create(night);
    lv_obj_remove_style_all(s_night_rows);
    lv_obj_set_size(s_night_rows, inner, 76);
    lv_obj_align(s_night_rows, LV_ALIGN_BOTTOM_LEFT, 0, 0);
    lv_obj_remove_flag(s_night_rows, LV_OBJ_FLAG_SCROLLABLE);
    int col = (inner - 2 * 40) / 3;
    s_start_lbl = stepper(s_night_rows, 0, col, "FROM", STEP_START);
    s_end_lbl = stepper(s_night_rows, col + 40, col, "TO", STEP_END);
    s_level_lbl = stepper(s_night_rows, 2 * (col + 40), col, "LEVEL", STEP_LEVEL);

    if (!dimmable) {
        lv_obj_add_state(s_slider, LV_STATE_DISABLED);
        for (int i = 0; i < N_PRESETS; i++) lv_obj_add_state(s_preset[i], LV_STATE_DISABLED);
        lv_obj_add_flag(night, LV_OBJ_FLAG_HIDDEN);
        lv_obj_t *note = ui_label(card, g_font_16, COL_MUTED, "This screen's backlight only turns on and off.");
        lv_obj_align(note, LV_ALIGN_TOP_MID, 0, 4);
    }

    sound_init();   // the saved sound settings, where there is a sound hat
    apply();   // the saved level (or the night level), from boot on
    lv_timer_create(tick_cb, 30 * 1000, NULL);
}
