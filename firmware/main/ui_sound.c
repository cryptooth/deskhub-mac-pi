// Sound panel, for a Pi that is an AirPlay speaker (hub/src/sound_host.c), opened
// from the speaker button on the Display page (only where board_has_sound()):
//
//   - Music: bass, treble, loudness and a high-pass for small speakers, heard at once;
//   - Alert sounds: a chime when Claude Code needs you, a timer ends, a 3D print
//     finishes or fails, or a calendar event is 5 minutes away. Quiet while night
//     dimming is on (Display page).
//
// Everything is saved to NVS and set again at boot. This file also starts the
// AirPlay now-playing poller (airplay_host.c).
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "board.h"
#include "icons.h"
#include "nvs.h"
#include "ui_internal.h"

#define DB_MIN -9
#define DB_MAX 9
#define DEF_BASS 3
#define DEF_TREBLE -3
#define DEF_ALERT_VOL 60

enum { CAT_CLAUDE, CAT_TIMER, CAT_PRINT, CAT_CALENDAR, N_CATS };
static const char *const CAT_NAME[N_CATS] = {"Claude Code needs you", "Timer done", "3D print done or failed",
                                             "Calendar, 5 min before"};
static const char *const CAT_KEY[N_CATS] = {"snd_a_claude", "snd_a_timer", "snd_a_print", "snd_a_cal"};

static int s_bass = DEF_BASS, s_treble = DEF_TREBLE, s_alert_vol = DEF_ALERT_VOL;
static bool s_loud = true, s_small = true, s_cat[N_CATS] = {true, true, true, true};
static lv_obj_t *s_root, *s_bass_sl, *s_treble_sl, *s_bass_val, *s_treble_val, *s_loud_sw, *s_small_sw;
static lv_obj_t *s_vol_sl, *s_vol_val, *s_cat_sw[N_CATS];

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
    if (nvs_get_u8(h, "snd_a_vol", &v) == ESP_OK && v <= 100) s_alert_vol = v;
    for (int i = 0; i < N_CATS; i++)
        if (nvs_get_u8(h, CAT_KEY[i], &v) == ESP_OK) s_cat[i] = v != 0;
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
    nvs_set_u8(h, "snd_a_vol", (uint8_t)s_alert_vol);
    for (int i = 0; i < N_CATS; i++) nvs_set_u8(h, CAT_KEY[i], s_cat[i]);
    nvs_commit(h);
    nvs_close(h);
}

static void apply(void)
{
    board_sound_set(s_bass, s_treble, s_loud, s_small);
}

// ---- alerts -------------------------------------------------------------------------

static void chime(int cat, int which)
{
    if (!board_has_sound() || !s_cat[cat] || s_alert_vol <= 0 || display_quiet_now()) return;
    board_sound_chime(which, s_alert_vol);
}

void sound_on_alert(const char *kind)
{
    chime(CAT_CLAUDE, strcmp(kind, "permission") == 0 ? BOARD_CHIME_ASK : BOARD_CHIME_DONE);
}

void sound_on_timer_done(void)
{
    chime(CAT_TIMER, BOARD_CHIME_TIMER);
}

// Called with the new list before it replaces g_printers.
void sound_on_printers(const hub_printer_t *p, int n)
{
    for (int i = 0; i < n; i++) {
        const hub_printer_t *old = NULL;
        for (int j = 0; j < g_printer_count; j++)
            if (!strcmp(g_printers[j].name, p[i].name)) old = &g_printers[j];
        if (!old || !strcmp(old->state, p[i].state)) continue;
        bool was_busy = !strcmp(old->state, "RUNNING") || !strcmp(old->state, "PAUSE") ||
                        !strcmp(old->state, "PREPARE");
        if (!was_busy) continue;
        if (!strcmp(p[i].state, "FINISH")) chime(CAT_PRINT, BOARD_CHIME_PRINT_DONE);
        else if (!strcmp(p[i].state, "FAILED")) chime(CAT_PRINT, BOARD_CHIME_PRINT_FAIL);
    }
}

static void calendar_cb(lv_timer_t *t)
{
    (void)t;
    // Each event once: remember the last few that chimed.
    static uint32_t done[16];
    static int next;
    time_t now = time(NULL);
    for (int i = 0; i < g_event_count; i++) {
        const hub_event_t *e = &g_events[i];
        double ahead = difftime(e->start, now);
        if (e->all_day || ahead <= 0 || ahead > 5 * 60) continue;
        uint32_t key = (uint32_t)e->start * 31u;
        for (const char *c = e->title; *c; c++) key = key * 33u + (uint8_t)*c;
        bool seen = false;
        for (int k = 0; k < 16; k++) seen |= done[k] == key;
        if (seen) continue;
        done[next] = key;
        next = (next + 1) % 16;
        chime(CAT_CALENDAR, BOARD_CHIME_CALENDAR);
        break;
    }
}

void sound_init(void)
{
    if (!board_has_sound()) return;
    load();
    apply();
    board_airplay_start();
    lv_timer_create(calendar_cb, 20 * 1000, NULL);
}

// ---- panel -----------------------------------------------------------------------------

static void show_values(void)
{
    char buf[16];
    snprintf(buf, sizeof(buf), s_bass ? "%+d dB" : "0 dB", s_bass);
    lv_label_set_text(s_bass_val, buf);
    snprintf(buf, sizeof(buf), s_treble ? "%+d dB" : "0 dB", s_treble);
    lv_label_set_text(s_treble_val, buf);
    if (s_alert_vol > 0) snprintf(buf, sizeof(buf), "%d%%", s_alert_vol);
    else snprintf(buf, sizeof(buf), "Off");
    lv_label_set_text(s_vol_val, buf);
}

static void set_checked(lv_obj_t *o, bool on)
{
    if (on) lv_obj_add_state(o, LV_STATE_CHECKED);
    else lv_obj_remove_state(o, LV_STATE_CHECKED);
}

static void sync_controls(void)
{
    lv_slider_set_value(s_bass_sl, s_bass, LV_ANIM_OFF);
    lv_slider_set_value(s_treble_sl, s_treble, LV_ANIM_OFF);
    lv_slider_set_value(s_vol_sl, s_alert_vol / 10, LV_ANIM_OFF);
    set_checked(s_loud_sw, s_loud);
    set_checked(s_small_sw, s_small);
    for (int i = 0; i < N_CATS; i++) set_checked(s_cat_sw[i], s_cat[i]);
    show_values();
}

static void slider_cb(lv_event_t *e)
{
    s_bass = lv_slider_get_value(s_bass_sl);
    s_treble = lv_slider_get_value(s_treble_sl);
    s_alert_vol = lv_slider_get_value(s_vol_sl) * 10;
    show_values();
    if (lv_event_get_code(e) == LV_EVENT_RELEASED) {
        if (lv_event_get_target(e) == s_vol_sl) board_sound_chime(BOARD_CHIME_DONE, s_alert_vol);   // hear the level
        else apply();
        save();
    }
}

static void switch_cb(lv_event_t *e)
{
    (void)e;
    s_loud = lv_obj_has_state(s_loud_sw, LV_STATE_CHECKED);
    s_small = lv_obj_has_state(s_small_sw, LV_STATE_CHECKED);
    for (int i = 0; i < N_CATS; i++) s_cat[i] = lv_obj_has_state(s_cat_sw[i], LV_STATE_CHECKED);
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

static void test_cb(lv_event_t *e)
{
    (void)e;
    board_sound_chime(BOARD_CHIME_ASK, s_alert_vol > 0 ? s_alert_vol : DEF_ALERT_VOL);
}

static void close_cb(lv_event_t *e)
{
    (void)e;
    lv_obj_add_flag(s_root, LV_OBJ_FLAG_HIDDEN);
}

static lv_obj_t *slider(lv_obj_t *card, int x, int y, int w, const char *name, int lo, int hi, bool sym,
                        lv_obj_t **val)
{
    const int name_w = 84, val_w = 70;
    lv_obj_t *l = ui_label(card, g_font_20, COL_TEXT, name);
    lv_obj_set_pos(l, x, y - 12);
    lv_obj_t *s = lv_slider_create(card);
    lv_obj_set_size(s, w - name_w - val_w - 24, 14);
    lv_obj_set_pos(s, x + name_w + 8, y - 7);
    lv_slider_set_range(s, lo, hi);
    if (sym) lv_slider_set_mode(s, LV_SLIDER_MODE_SYMMETRICAL);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_MAIN);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_INDICATOR);
    lv_obj_set_style_bg_color(s, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_KNOB);
    lv_obj_set_style_pad_all(s, 9, LV_PART_KNOB);
    lv_obj_set_ext_click_area(s, 18);
    lv_obj_add_event_cb(s, slider_cb, LV_EVENT_VALUE_CHANGED, NULL);
    lv_obj_add_event_cb(s, slider_cb, LV_EVENT_RELEASED, NULL);
    *val = ui_label(card, g_font_20, COL_MUTED, "");
    lv_obj_set_width(*val, val_w);
    lv_obj_set_style_text_align(*val, LV_TEXT_ALIGN_RIGHT, 0);
    lv_obj_set_pos(*val, x + w - val_w, y - 12);
    return s;
}

static lv_obj_t *toggle(lv_obj_t *card, int x, int y, int w, const lv_font_t *font, const char *name,
                        const char *hint, int sw_w, int sw_h)
{
    lv_obj_t *l = ui_label(card, font, COL_TEXT, name);
    lv_obj_set_pos(l, x, hint ? y - 22 : y - lv_font_get_line_height(font) / 2);
    if (hint) {
        lv_obj_t *h = ui_label(card, g_font_14, COL_MUTED, hint);
        lv_obj_set_pos(h, x, y + 2);
    }
    lv_obj_t *sw = lv_switch_create(card);
    lv_obj_set_size(sw, sw_w, sw_h);
    lv_obj_set_pos(sw, x + w - sw_w, y - sw_h / 2);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_ACCENT), LV_PART_INDICATOR | LV_STATE_CHECKED);
    lv_obj_set_style_bg_color(sw, lv_color_hex(COL_TEXT), LV_PART_KNOB);
    lv_obj_set_ext_click_area(sw, 8);
    lv_obj_add_event_cb(sw, switch_cb, LV_EVENT_VALUE_CHANGED, NULL);
    return sw;
}

static lv_obj_t *pill(lv_obj_t *card, const char *text, lv_event_cb_t cb)
{
    lv_obj_t *b = lv_button_create(card);
    lv_obj_remove_style_all(b);
    lv_obj_set_size(b, 130, 44);
    lv_obj_set_style_radius(b, 22, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(COL_CARD_HI), 0);
    lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(COL_PRESSED), LV_STATE_PRESSED);
    lv_obj_t *l = ui_label(b, g_font_20, COL_MUTED, text);
    lv_obj_center(l);
    lv_obj_add_event_cb(b, cb, LV_EVENT_CLICKED, NULL);
    return b;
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

    int cw = BOARD_WIDTH - 50, ch = BOARD_HEIGHT - 40, pad = 24, w = cw - 2 * pad;
    int gap = 40, col = (w - gap) / 2, rx = col + gap;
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

    // Music, on the left.
    lv_obj_t *m = ui_label(card, g_font_14, COL_MUTED, "MUSIC");
    lv_obj_set_pos(m, 0, 50);
    s_bass_sl = slider(card, 0, 100, col, "Bass", DB_MIN, DB_MAX, true, &s_bass_val);
    s_treble_sl = slider(card, 0, 150, col, "Treble", DB_MIN, DB_MAX, true, &s_treble_val);
    s_loud_sw = toggle(card, 0, 214, col, g_font_20, "Loudness", "Fuller sound at low volume", 60, 32);
    s_small_sw = toggle(card, 0, 274, col, g_font_20, "Small speakers", "Leaves out deep bass", 60, 32);

    // Alert sounds, on the right.
    lv_obj_t *a = ui_label(card, g_font_14, COL_MUTED, "ALERT SOUNDS");
    lv_obj_set_pos(a, rx, 50);
    lv_obj_t *q = ui_label(card, g_font_14, COL_DIM, "quiet during night dimming");
    lv_obj_set_pos(q, rx + 118, 50);
    s_vol_sl = slider(card, rx, 100, col, "Volume", 0, 10, false, &s_vol_val);
    for (int i = 0; i < N_CATS; i++)
        s_cat_sw[i] = toggle(card, rx, 150 + i * 44, col, g_font_16, CAT_NAME[i], NULL, 52, 28);

    lv_obj_t *reset = pill(card, "Reset", reset_cb);
    lv_obj_align(reset, LV_ALIGN_BOTTOM_LEFT, 0, 0);
    lv_obj_t *test = pill(card, "Test", test_cb);
    lv_obj_align(test, LV_ALIGN_BOTTOM_LEFT, rx, 0);
}

void sound_panel_open(void)
{
    if (!s_root) build();
    sync_controls();
    lv_obj_remove_flag(s_root, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(s_root);
}
