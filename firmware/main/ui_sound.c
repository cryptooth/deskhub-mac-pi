// Sound panel: bass, treble, loudness and a high-pass for small speakers, for the
// AirPlay speaker on the Pi (see hub/src/sound_host.c). Opened from the speaker button
// on the Display page, which only shows where board_has_sound(). Changes are heard
// at once; they are saved to NVS and set again at boot.
#include <stdio.h>

#include "board.h"
#include "icons.h"
#include "nvs.h"
#include "ui_internal.h"

#define DB_MIN -9
#define DB_MAX 9
#define DEF_BASS 3
#define DEF_TREBLE -3

static int s_bass = DEF_BASS, s_treble = DEF_TREBLE;
static bool s_loud = true, s_small = true;
static lv_obj_t *s_root, *s_bass_sl, *s_treble_sl, *s_bass_val, *s_treble_val, *s_loud_sw, *s_small_sw;

static void load(void)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READONLY, &h) != ESP_OK) return;
    uint8_t v;
    // dB are kept with +20 added, to fit a u8.
    if (nvs_get_u8(h, "snd_bass", &v) == ESP_OK && v >= 20 + DB_MIN && v <= 20 + DB_MAX) s_bass = v - 20;
    if (nvs_get_u8(h, "snd_treb", &v) == ESP_OK && v >= 20 + DB_MIN && v <= 20 + DB_MAX) s_treble = v - 20;
    if (nvs_get_u8(h, "snd_loud", &v) == ESP_OK) s_loud = v != 0;
    if (nvs_get_u8(h, "snd_small", &v) == ESP_OK) s_small = v != 0;
    nvs_close(h);
}

static void save(void)
{
    nvs_handle_t h;
    if (nvs_open("hub", NVS_READWRITE, &h) != ESP_OK) return;
    nvs_set_u8(h, "snd_bass", (uint8_t)(s_bass + 20));
    nvs_set_u8(h, "snd_treb", (uint8_t)(s_treble + 20));
    nvs_set_u8(h, "snd_loud", s_loud);
    nvs_set_u8(h, "snd_small", s_small);
    nvs_commit(h);
    nvs_close(h);
}

static void apply(void)
{
    board_sound_set(s_bass, s_treble, s_loud, s_small);
}

void sound_init(void)
{
    if (!board_has_sound()) return;
    load();
    apply();
}

static void show_values(void)
{
    char buf[16];
    snprintf(buf, sizeof(buf), s_bass ? "%+d dB" : "0 dB", s_bass);
    lv_label_set_text(s_bass_val, buf);
    snprintf(buf, sizeof(buf), s_treble ? "%+d dB" : "0 dB", s_treble);
    lv_label_set_text(s_treble_val, buf);
}

static void sync_controls(void)
{
    lv_slider_set_value(s_bass_sl, s_bass, LV_ANIM_OFF);
    lv_slider_set_value(s_treble_sl, s_treble, LV_ANIM_OFF);
    if (s_loud) lv_obj_add_state(s_loud_sw, LV_STATE_CHECKED);
    else lv_obj_remove_state(s_loud_sw, LV_STATE_CHECKED);
    if (s_small) lv_obj_add_state(s_small_sw, LV_STATE_CHECKED);
    else lv_obj_remove_state(s_small_sw, LV_STATE_CHECKED);
    show_values();
}

static void slider_cb(lv_event_t *e)
{
    s_bass = lv_slider_get_value(s_bass_sl);
    s_treble = lv_slider_get_value(s_treble_sl);
    show_values();
    if (lv_event_get_code(e) == LV_EVENT_RELEASED) {
        apply();
        save();
    }
}

static void switch_cb(lv_event_t *e)
{
    (void)e;
    s_loud = lv_obj_has_state(s_loud_sw, LV_STATE_CHECKED);
    s_small = lv_obj_has_state(s_small_sw, LV_STATE_CHECKED);
    apply();
    save();
}

static void reset_cb(lv_event_t *e)
{
    (void)e;
    s_bass = DEF_BASS;
    s_treble = DEF_TREBLE;
    s_loud = s_small = true;
    sync_controls();
    apply();
    save();
}

static void close_cb(lv_event_t *e)
{
    (void)e;
    lv_obj_add_flag(s_root, LV_OBJ_FLAG_HIDDEN);
}

static lv_obj_t *slider_row(lv_obj_t *card, int y, int w, const char *name, lv_obj_t **val)
{
    lv_obj_t *l = ui_label(card, g_font_20, COL_TEXT, name);
    lv_obj_set_pos(l, 0, y - 12);
    lv_obj_t *s = lv_slider_create(card);
    lv_obj_set_size(s, w - 140 - 100, 14);
    lv_obj_set_pos(s, 140, y - 7);
    lv_slider_set_range(s, DB_MIN, DB_MAX);
    lv_slider_set_mode(s, LV_SLIDER_MODE_SYMMETRICAL);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_MAIN);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_INDICATOR);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_KNOB);
    lv_obj_set_style_pad_all(s, 9, LV_PART_KNOB);
    lv_obj_set_ext_click_area(s, 24);
    lv_obj_add_event_cb(s, slider_cb, LV_EVENT_VALUE_CHANGED, NULL);
    lv_obj_add_event_cb(s, slider_cb, LV_EVENT_RELEASED, NULL);
    *val = ui_label(card, g_font_20, COL_MUTED, "");
    lv_obj_set_width(*val, 80);
    lv_obj_set_style_text_align(*val, LV_TEXT_ALIGN_RIGHT, 0);
    lv_obj_set_pos(*val, w - 80, y - 12);
    return s;
}

static lv_obj_t *switch_row(lv_obj_t *card, int y, int w, const char *name, const char *hint)
{
    lv_obj_t *l = ui_label(card, g_font_20, COL_TEXT, name);
    lv_obj_set_pos(l, 0, y - 22);
    lv_obj_t *h = ui_label(card, g_font_14, COL_MUTED, hint);
    lv_obj_set_pos(h, 0, y + 4);
    lv_obj_t *sw = lv_switch_create(card);
    lv_obj_set_size(sw, 64, 34);
    lv_obj_set_pos(sw, w - 64, y - 17);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR | LV_STATE_CHECKED);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_ext_click_area(sw, 12);
    lv_obj_add_event_cb(sw, switch_cb, LV_EVENT_VALUE_CHANGED, NULL);
    return sw;
}

static void build(void)
{
    s_root = lv_obj_create(lv_layer_top());
    lv_obj_remove_style_all(s_root);
    lv_obj_set_size(s_root, BOARD_WIDTH, BOARD_HEIGHT);
    lv_obj_set_style_bg_color(s_root, lv_color_hex(COL_BG), 0);
    lv_obj_set_style_bg_opa(s_root, LV_OPA_70, 0);
    lv_obj_add_flag(s_root, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_remove_flag(s_root, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(s_root, close_cb, LV_EVENT_CLICKED, NULL);   // a tap outside closes it

    int cw = 640, ch = 400, pad = 28, w = cw - 2 * pad;
    lv_obj_t *card = ui_card(s_root);
    lv_obj_set_size(card, cw, ch);
    lv_obj_center(card);
    lv_obj_set_style_pad_all(card, pad, 0);
    lv_obj_add_flag(card, LV_OBJ_FLAG_CLICKABLE);   // taps on the card stay on it
    lv_obj_remove_flag(card, LV_OBJ_FLAG_SCROLLABLE);

    lv_obj_t *cap = ui_caption(card, "SOUND");
    lv_obj_set_pos(cap, 0, 0);
    lv_obj_t *sub = ui_label(card, g_font_14, COL_DIM, "AirPlay speaker \"DeskHub\"");
    lv_obj_set_pos(sub, 90, 1);
    lv_obj_t *x = ui_round_button(card, 44, COL_CARD_HI, g_icon_24, ICON_CLOSE, close_cb, NULL);
    lv_obj_align(x, LV_ALIGN_TOP_RIGHT, 0, -10);

    s_bass_sl = slider_row(card, 72, w, "Bass", &s_bass_val);
    s_treble_sl = slider_row(card, 130, w, "Treble", &s_treble_val);
    s_loud_sw = switch_row(card, 200, w, "Loudness", "Fuller sound at low volume");
    s_small_sw = switch_row(card, 262, w, "Small speakers", "Leaves out deep bass they can't play");

    lv_obj_t *reset = lv_button_create(card);
    lv_obj_remove_style_all(reset);
    lv_obj_set_size(reset, 140, 44);
    lv_obj_set_style_radius(reset, 22, 0);
    lv_obj_set_style_bg_color(reset, lv_color_hex(COL_CARD_HI), 0);
    lv_obj_set_style_bg_opa(reset, LV_OPA_COVER, 0);
    lv_obj_set_style_bg_color(reset, lv_color_hex(COL_PRESSED), LV_STATE_PRESSED);
    lv_obj_t *rl = ui_label(reset, g_font_20, COL_MUTED, "Reset");
    lv_obj_center(rl);
    lv_obj_add_event_cb(reset, reset_cb, LV_EVENT_CLICKED, NULL);
    lv_obj_align(reset, LV_ALIGN_BOTTOM_LEFT, 0, 0);
    lv_obj_t *note = ui_label(card, g_font_14, COL_DIM, "Changes play right away.");
    lv_obj_align(note, LV_ALIGN_BOTTOM_RIGHT, 0, -12);
}

void sound_panel_open(void)
{
    if (!s_root) build();
    sync_controls();
    lv_obj_remove_flag(s_root, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(s_root);
}
