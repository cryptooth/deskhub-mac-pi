// Display page: the backlight level (a slider and a few presets) and a button that
// turns the screen off until the next touch. The level is saved to NVS and set again
// at boot. Always in the navigation bar, so the screen can be dimmed at any time.
#include <stdio.h>

#include "display.h"
#include "icons.h"
#include "nvs.h"
#include "ui_internal.h"

#define MIN_PCT 5
static const int PRESETS[] = {10, 25, 50, 75, 100};
#define N_PRESETS ((int)(sizeof(PRESETS) / sizeof(PRESETS[0])))

static lv_obj_t *s_slider, *s_value, *s_preset[N_PRESETS];
static int s_pct = 100;

static void save(void)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READWRITE, &h) == ESP_OK) {
        nvs_set_u8(h, "bright", (uint8_t)s_pct);
        nvs_commit(h);
        nvs_close(h);
    }
}

static void show(void)
{
    char buf[8];
    snprintf(buf, sizeof(buf), "%d%%", s_pct);
    lv_label_set_text(s_value, buf);
    if (lv_slider_get_value(s_slider) != s_pct) lv_slider_set_value(s_slider, s_pct, LV_ANIM_OFF);
    for (int i = 0; i < N_PRESETS; i++) {
        bool sel = PRESETS[i] == s_pct;
        lv_obj_set_style_border_color(s_preset[i], lv_color_hex(sel ? COL_ACCENT : COL_BORDER), 0);
        lv_obj_set_style_text_color(lv_obj_get_child(s_preset[i], 0), lv_color_hex(sel ? COL_TEXT : COL_MUTED), 0);
    }
}

static void set_pct(int pct, bool persist)
{
    if (pct < MIN_PCT) pct = MIN_PCT;
    if (pct > 100) pct = 100;
    s_pct = pct;
    board_set_brightness(pct);
    show();
    if (persist) save();
}

static void slider_cb(lv_event_t *e)
{
    // Follow the finger; save once it lets go.
    set_pct(lv_slider_get_value(s_slider), lv_event_get_code(e) == LV_EVENT_RELEASED);
}

static void preset_cb(lv_event_t *e)
{
    set_pct((int)(intptr_t)lv_event_get_user_data(e), true);
}

static void off_cb(lv_event_t *e)
{
    (void)e;
    display_sleep_now();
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

void display_page_create(lv_obj_t *page)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READONLY, &h) == ESP_OK) {
        uint8_t v;
        if (nvs_get_u8(h, "bright", &v) == ESP_OK && v >= MIN_PCT && v <= 100) s_pct = v;
        nvs_close(h);
    }
    bool dimmable = board_has_brightness();

    // ---- Brightness ----
    int top_h = CONTENT_H * 62 / 100;
    lv_obj_t *card = ui_card(page);
    lv_obj_set_size(card, CONTENT_W, top_h);
    lv_obj_set_pos(card, 0, 0);
    int inner = CONTENT_W - 34;

    lv_obj_t *cap = ui_caption(card, "BRIGHTNESS");
    lv_obj_set_pos(cap, 0, 0);
    s_value = ui_label(card, g_font_48, COL_TEXT, "");
    lv_obj_align(s_value, LV_ALIGN_TOP_RIGHT, 0, -6);

    int row_y = (top_h - 34) / 2 - 8;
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
        s_preset[i] = pill(card, bw, 48, buf, preset_cb, (void *)(intptr_t)PRESETS[i]);
        lv_obj_align(s_preset[i], LV_ALIGN_BOTTOM_LEFT, i * (bw + 12), 0);
    }
    if (!dimmable) {
        lv_obj_add_state(s_slider, LV_STATE_DISABLED);
        for (int i = 0; i < N_PRESETS; i++) lv_obj_add_state(s_preset[i], LV_STATE_DISABLED);
        lv_obj_t *note = ui_label(card, g_font_16, COL_MUTED, "This screen's backlight only turns on and off.");
        lv_obj_align(note, LV_ALIGN_TOP_MID, 0, 4);
    }

    // ---- Screen off ----
    lv_obj_t *off = ui_card(page);
    lv_obj_set_size(off, CONTENT_W, CONTENT_H - top_h - 16);
    lv_obj_set_pos(off, 0, top_h + 16);
    lv_obj_t *t = ui_label(off, g_font_24, COL_TEXT, "Screen off");
    lv_obj_align(t, LV_ALIGN_LEFT_MID, 0, -14);
    lv_obj_t *sub = ui_label(off, g_font_16, COL_MUTED, "Touch the screen to turn it back on.");
    lv_obj_align(sub, LV_ALIGN_LEFT_MID, 0, 16);
    lv_obj_t *btn = ui_round_button(off, 64, COL_CARD_HI, g_icon_32, ICON_POWER_SETTINGS, off_cb, NULL);
    lv_obj_align(btn, LV_ALIGN_RIGHT_MID, 0, 0);

    set_pct(s_pct, false);   // the saved level, from boot on
}
