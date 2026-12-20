// Waveshare ESP32-S3-Touch-LCD-4.3B: 800x480 RGB panel, GT911 touch,
// CH422G I/O expander for touch reset, LCD reset and backlight.
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include "esp_err.h"
#include "esp_lcd_types.h"

#ifdef DESKHUB_HOST
// The Pi hub picks its width at start-up: wider than 800 on panels whose pixels
// aren't square (the Raspberry Pi 7" display), so the UI fills them and stays round.
int hub_board_width(void);
// What the screens call the companion's computer (hub.conf `computer`, default "Mac").
const char *hub_computer_name(void);
#define BOARD_WIDTH      hub_board_width()
#define BOARD_WIDTH_MAX  960
#else
#define BOARD_WIDTH  800
#endif
#define BOARD_HEIGHT 480

esp_err_t board_init(void);
esp_lcd_panel_handle_t board_panel(void);
void board_backlight(bool on);
// Backlight level, 5-100 %. board_has_brightness() is false where the panel only turns on and off.
bool board_has_brightness(void);
void board_set_brightness(int pct);
// Screen rotation in degrees. board_can_rotate() is false where the panel is fixed.
// The Display page saves a new one to NVS ("rotate") and restarts.
bool board_can_rotate(void);
int board_rotation(void);
// Sound tuning for an AirPlay speaker on the board (the Pi with a DAC hat and
// Shairport Sync). board_has_sound() is false where there is none. Bass and treble
// in dB (-12..12); small_speakers cuts the deep bass that small drivers can't play.
bool board_has_sound(void);
void board_sound_set(int bass_db, int treble_db, bool loudness, bool small_speakers);
// A short chime on that speaker, mixed over any music (0-100 %).
enum { BOARD_CHIME_ASK, BOARD_CHIME_DONE, BOARD_CHIME_TIMER, BOARD_CHIME_PRINT_DONE, BOARD_CHIME_PRINT_FAIL,
       BOARD_CHIME_CALENDAR };
void board_sound_chime(int chime, int volume_pct);
// What the AirPlay speaker plays, shown as now playing (ui_set_airplay); the media
// buttons then go to the sender: "toggle", "next" or "prev".
void board_airplay_start(void);
void board_airplay_command(const char *cmd);
// Returns true while a finger is down; x/y get the first touch point.
bool board_touch_read(uint16_t *x, uint16_t *y);
