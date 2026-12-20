// Home Assistant page: entity cards on a 6 x 4 grid, placed and kept live by the
// companion ({"type":"ha",...}). A tap goes back as ha_tap; a light's or cover's
// slider as ha_level; a thermostat's -/+ as ha_temp. The hub never talks to Home
// Assistant itself, so the token stays on the computer.
#include <stdio.h>
#include <string.h>

#include "hub_server.h"
#include "icons.h"
#include "ui_internal.h"

#define COLS 6
#define ROWS 4
#define P 10              // card padding
#define CTRL_H 40         // slider / thermostat row in big cards

typedef struct {
    lv_obj_t *card, *icon, *name, *value, *sub, *slider, *target;
    const lv_font_t *value_font;
    bool dragging;
} card_t;

static hub_ha_t s_ha;
static card_t s_cards[HUB_MAX_HA];
static lv_obj_t *s_grid, *s_empty, *s_empty_msg, *s_empty_sub;
static char s_sig[HUB_MAX_HA * 64];   // layout last built, to update in place when only states change

static bool tappable(int kind) { return kind == HA_TOGGLE || kind == HA_LIGHT || kind == HA_LEVEL || kind == HA_BUTTON; }
static bool big(const hub_ha_item_t *it) { return it->w >= 2 && it->h >= 2; }

static void send_msg(const char *type, int i, const char *key, int v)
{
    char buf[80];
    if (key) snprintf(buf, sizeof(buf), "{\"type\":\"%s\",\"i\":%d,\"%s\":%d}", type, i, key, v);
    else snprintf(buf, sizeof(buf), "{\"type\":\"%s\",\"i\":%d}", type, i);
    hub_server_send(buf);
}

static void tap_cb(lv_event_t *e)
{
    int i = (int)(intptr_t)lv_event_get_user_data(e);
    if (i < 0 || i >= s_ha.n || !g_pc_online || !s_ha.online) return;
    send_msg("ha_tap", i, NULL, 0);
    // Show the flip at once; the real state follows in a moment.
    if (s_ha.items[i].kind != HA_BUTTON) {
        if (lv_obj_has_state(s_cards[i].card, LV_STATE_CHECKED)) lv_obj_remove_state(s_cards[i].card, LV_STATE_CHECKED);
        else lv_obj_add_state(s_cards[i].card, LV_STATE_CHECKED);
    }
}

static void slider_cb(lv_event_t *e)
{
    int i = (int)(intptr_t)lv_event_get_user_data(e);
    lv_event_code_t code = lv_event_get_code(e);
    card_t *c = &s_cards[i];
    if (code == LV_EVENT_PRESSED) c->dragging = true;
    if (code == LV_EVENT_VALUE_CHANGED && c->value) lv_label_set_text_fmt(c->value, "%d%%", (int)lv_slider_get_value(c->slider));
    if (code == LV_EVENT_RELEASED || code == LV_EVENT_PRESS_LOST) {
        c->dragging = false;
        if (g_pc_online && s_ha.online) send_msg("ha_level", i, "level", (int)lv_slider_get_value(c->slider));
    }
}

static void temp_cb(lv_event_t *e)
{
    int code = (int)(intptr_t)lv_event_get_user_data(e);
    if (!g_pc_online || !s_ha.online) return;
    send_msg("ha_temp", code / 2, "delta", (code & 1) ? 1 : -1);
}

// ---- building ---------------------------------------------------------------------

static void style_card(lv_obj_t *b, lv_color_t tint, int w, int h)
{
    lv_obj_remove_style_all(b);
    lv_obj_set_style_radius(b, 14, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(COL_CARD), 0);
    lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(b, lv_color_hex(COL_BORDER), 0);
    lv_obj_set_style_border_width(b, 1, 0);
    // "On": a wash of the card's colour and an edge in it.
    lv_obj_set_style_bg_color(b, lv_color_mix(tint, lv_color_hex(COL_CARD), 72), LV_STATE_CHECKED);
    lv_obj_set_style_border_color(b, tint, LV_STATE_CHECKED);
    lv_obj_set_style_border_width(b, 2, LV_STATE_CHECKED);
    lv_obj_set_style_opa(b, LV_OPA_40, LV_STATE_DISABLED);
    lv_obj_remove_flag(b, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_style_transform_pivot_x(b, w / 2, 0);
    lv_obj_set_style_transform_pivot_y(b, h / 2, 0);
}

static lv_obj_t *round_btn(lv_obj_t *parent, int size, const char *glyph, void *user)
{
    lv_obj_t *b = ui_round_button(parent, size, COL_CARD_HI, g_icon_24, glyph, temp_cb, user);
    return b;
}

static void build_card(int i, int x, int y, int w, int h)
{
    const hub_ha_item_t *it = &s_ha.items[i];
    card_t *c = &s_cards[i];
    memset(c, 0, sizeof(*c));
    lv_color_t tint = lv_color_hex(it->color);
    bool tap = tappable(it->kind);

    lv_obj_t *b = tap ? lv_button_create(s_grid) : lv_obj_create(s_grid);
    style_card(b, tint, w, h);
    lv_obj_set_size(b, w, h);
    lv_obj_set_pos(b, x, y);
    if (tap) {
        lv_obj_set_style_bg_color(b, lv_color_hex(COL_CARD_HI), LV_STATE_PRESSED);
        lv_obj_set_style_transform_scale(b, 242, LV_STATE_PRESSED);
        lv_obj_add_event_cb(b, tap_cb, LV_EVENT_CLICKED, (void *)(intptr_t)i);
    } else {
        lv_obj_remove_flag(b, LV_OBJ_FLAG_CLICKABLE);
    }
    c->card = b;

    bool large = big(it);
    bool wide_row = it->h == 1 && it->w >= 2;      // icon on the left, text beside it
    bool sensor = it->kind == HA_SENSOR;
    bool ctrl = large && (it->kind == HA_LIGHT || it->kind == HA_LEVEL || it->kind == HA_CLIMATE);
    const lv_font_t *icon_font = large ? g_icon_48 : g_icon_32;
    int icon_px = large ? 48 : 32;
    char glyph[5];
    ui_utf8_glyph(glyph, it->glyph);
    c->icon = ui_label(b, icon_font, COL_MUTED, glyph);

    const lv_font_t *name_font = (w < 110 || h < 90) ? g_font_14 : g_font_16;
    const lv_font_t *value_font = sensor ? (large ? g_font_48 : wide_row ? g_font_28 : (w < 110 ? g_font_20 : g_font_24))
                                         : (large ? g_font_24 : g_font_16);
    c->name = ui_label(b, name_font, sensor ? COL_MUTED : COL_TEXT, it->name);
    c->value = ui_label(b, value_font, sensor ? COL_TEXT : COL_MUTED, "");
    c->value_font = value_font;
    lv_label_set_long_mode(c->value, LV_LABEL_LONG_CLIP);
    ui_marquee(c->name);

    if (wide_row) {
        // [icon]  Name
        //         Value
        int tx = P + icon_px + 10, tw = w - tx - P;
        lv_obj_align(c->icon, LV_ALIGN_LEFT_MID, P, 0);
        lv_obj_set_width(c->name, tw);
        lv_obj_set_width(c->value, tw);
        int nh = lv_font_get_line_height(name_font), vh = lv_font_get_line_height(value_font);
        int top = (h - nh - vh - 2) / 2;
        lv_obj_set_pos(c->name, tx, top);
        lv_obj_set_pos(c->value, tx, top + nh + 2);
    } else {
        // [icon]
        // Value
        // Name            (controls under it in a big card)
        lv_obj_set_pos(c->icon, P, P - 2);
        int bottom = h - P - (ctrl ? CTRL_H + 8 : 0);
        int nh = lv_font_get_line_height(name_font), vh = lv_font_get_line_height(value_font);
        lv_obj_set_width(c->name, w - 2 * P);
        lv_obj_set_width(c->value, w - 2 * P);
        lv_obj_set_pos(c->name, P, bottom - nh);
        lv_obj_set_pos(c->value, P, bottom - nh - vh);
        if (it->kind == HA_CLIMATE) {
            c->sub = ui_label(b, g_font_14, COL_MUTED, "");
            lv_obj_align(c->sub, LV_ALIGN_TOP_RIGHT, -P, P);
        }
    }

    if (ctrl && it->kind != HA_CLIMATE) {
        lv_obj_t *s = lv_slider_create(b);
        lv_obj_set_size(s, w - 2 * P - 16, 12);
        lv_obj_align(s, LV_ALIGN_BOTTOM_MID, 0, -P - (CTRL_H - 12) / 2);
        lv_slider_set_range(s, 0, 100);
        lv_obj_set_style_bg_color(s, lv_color_hex(COL_CARD_HI), LV_PART_MAIN);
        lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_MAIN);
        lv_obj_set_style_bg_color(s, tint, LV_PART_INDICATOR);
        lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_INDICATOR);
        lv_obj_set_style_bg_color(s, lv_color_hex(COL_TEXT), LV_PART_KNOB);
        lv_obj_set_style_bg_opa(s, LV_OPA_COVER, LV_PART_KNOB);
        lv_obj_set_style_pad_all(s, 8, LV_PART_KNOB);
        lv_obj_set_ext_click_area(s, 18);
        lv_obj_add_event_cb(s, slider_cb, LV_EVENT_PRESSED, (void *)(intptr_t)i);
        lv_obj_add_event_cb(s, slider_cb, LV_EVENT_VALUE_CHANGED, (void *)(intptr_t)i);
        lv_obj_add_event_cb(s, slider_cb, LV_EVENT_RELEASED, (void *)(intptr_t)i);
        lv_obj_add_event_cb(s, slider_cb, LV_EVENT_PRESS_LOST, (void *)(intptr_t)i);
        c->slider = s;
    } else if (ctrl) {
        //  (-)   22.5   (+)
        lv_obj_t *minus = round_btn(b, CTRL_H, ICON_REMOVE, (void *)(intptr_t)(i * 2));
        lv_obj_align(minus, LV_ALIGN_BOTTOM_LEFT, P, -P);
        lv_obj_t *plus = round_btn(b, CTRL_H, ICON_ADD, (void *)(intptr_t)(i * 2 + 1));
        lv_obj_align(plus, LV_ALIGN_BOTTOM_RIGHT, -P, -P);
        c->target = ui_label(b, g_font_24, COL_TEXT, "");
        lv_obj_set_width(c->target, w - 2 * P - 2 * CTRL_H);
        lv_obj_set_style_text_align(c->target, LV_TEXT_ALIGN_CENTER, 0);
        lv_obj_align(c->target, LV_ALIGN_BOTTOM_MID, 0, -P - (CTRL_H - lv_font_get_line_height(g_font_24)) / 2);
    }
}

// What a card shows now: on/off, value, slider, availability.
static void update_card(int i)
{
    const hub_ha_item_t *it = &s_ha.items[i];
    card_t *c = &s_cards[i];
    if (!c->card) return;
    lv_color_t tint = lv_color_hex(it->color);
    bool live = g_pc_online && s_ha.online;
    bool lit = it->on && it->avail && it->kind != HA_SENSOR;
    if (lit) lv_obj_add_state(c->card, LV_STATE_CHECKED);
    else lv_obj_remove_state(c->card, LV_STATE_CHECKED);
    if (!live || !it->avail) lv_obj_add_state(c->card, LV_STATE_DISABLED);
    else lv_obj_remove_state(c->card, LV_STATE_DISABLED);

    // Icons: in the card's colour when on (sensors always), grey when off.
    lv_color_t ic = (it->kind == HA_SENSOR || lit) ? lv_color_lighten(tint, 40) : lv_color_hex(COL_MUTED);
    lv_obj_set_style_text_color(c->icon, ic, 0);

    const char *value = !g_pc_online ? "" : !s_ha.online ? "Offline" : it->value;
    if (!c->dragging) lv_label_set_text(c->value, value);
    // "Unavailable" / "Offline" in a sensor's big type would not fit: say it small.
    bool quiet = !live || !it->avail;
    lv_obj_set_style_text_font(c->value, quiet && c->value_font->line_height > 24 ? g_font_16 : c->value_font, 0);
    if (it->kind != HA_SENSOR) lv_obj_set_style_text_color(c->value, lv_color_hex(lit ? COL_TEXT : COL_MUTED), 0);
    if (c->slider && !c->dragging) lv_slider_set_value(c->slider, it->on && it->level >= 0 ? it->level : (it->on ? 100 : 0), LV_ANIM_OFF);
    if (c->sub) lv_label_set_text(c->sub, it->sub);
    if (c->target) lv_label_set_text(c->target, it->target);
}

static void layout_sig(char *out, size_t n)
{
    out[0] = 0;
    char one[96];
    snprintf(one, sizeof(one), "%d|", (int)g_nav);
    strlcat(out, one, n);
    for (int i = 0; i < s_ha.n; i++) {
        const hub_ha_item_t *it = &s_ha.items[i];
        snprintf(one, sizeof(one), "%d,%d,%d,%d,%d,%lx,%lx,%s;", it->x, it->y, it->w, it->h, it->kind,
                 (unsigned long)it->glyph, (unsigned long)it->color, it->name);
        strlcat(out, one, n);
    }
}

static void rebuild(void)
{
    lv_obj_clean(s_grid);
    memset(s_cards, 0, sizeof(s_cards));
    const int W = CONTENT_W, H = CONTENT_H;
    const int gap = UI_COMPACT ? 8 : 12;
    // Edges from the cell grid, as on Home and in the settings page's preview.
    for (int i = 0; i < s_ha.n; i++) {
        const hub_ha_item_t *it = &s_ha.items[i];
        int x0 = it->x * (W + gap) / COLS, x1 = (it->x + it->w) * (W + gap) / COLS - gap;
        int y0 = it->y * (H + gap) / ROWS, y1 = (it->y + it->h) * (H + gap) / ROWS - gap;
        build_card(i, x0, y0, x1 - x0, y1 - y0);
    }
}

void ha_page_create(lv_obj_t *page)
{
    s_grid = lv_obj_create(page);
    lv_obj_remove_style_all(s_grid);
    lv_obj_set_size(s_grid, LV_PCT(100), LV_PCT(100));
    lv_obj_remove_flag(s_grid, LV_OBJ_FLAG_SCROLLABLE);

    s_empty = lv_obj_create(page);
    lv_obj_remove_style_all(s_empty);
    lv_obj_set_size(s_empty, LV_PCT(100), LV_PCT(100));
    lv_obj_remove_flag(s_empty, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_t *icon = ui_label(s_empty, g_icon_80, COL_DIM, ICON_HOUSE);
    lv_obj_align(icon, LV_ALIGN_CENTER, 0, -40);
    s_empty_msg = ui_label(s_empty, g_font_24, COL_MUTED, "No Home Assistant cards yet");
    lv_obj_align(s_empty_msg, LV_ALIGN_CENTER, 0, 24);
    s_empty_sub = ui_label(s_empty, g_font_16, COL_DIM, ui_pc("Add them in DeskHub settings on your PC"));
    lv_obj_align(s_empty_sub, LV_ALIGN_CENTER, 0, 56);
}

void ha_refresh(const hub_ha_t *ha)
{
    s_ha = *ha;
    if (s_ha.n == 0) {
        lv_obj_clean(s_grid);
        memset(s_cards, 0, sizeof(s_cards));
        s_sig[0] = 0;
        lv_obj_remove_flag(s_empty, LV_OBJ_FLAG_HIDDEN);
        return;
    }
    lv_obj_add_flag(s_empty, LV_OBJ_FLAG_HIDDEN);
    char sig[sizeof(s_sig)];
    layout_sig(sig, sizeof(sig));
    if (strcmp(sig, s_sig) != 0) {
        strlcpy(s_sig, sig, sizeof(s_sig));
        rebuild();
    }
    for (int i = 0; i < s_ha.n; i++) update_card(i);
}

void ha_set_online(bool online)
{
    (void)online;
    for (int i = 0; i < s_ha.n; i++) update_card(i);
}
