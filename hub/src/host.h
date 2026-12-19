// Host (Linux / macOS) internals of the hub.
#pragma once

#include <stdbool.h>
#include <stdint.h>
#include "hub_host.h"

hub_config_t *hub_cfg_mut(void);
void hub_cfg_load(const char *explicit_path);
bool hub_cfg_set(const char *key, const char *val);

// Screen backends. Each draws the 800x480 RGB565 frame in board_fb().
typedef struct {
    const char *name;
    bool (*init)(void);
    void (*present)(int x1, int y1, int x2, int y2);    // area changed (inclusive)
    void (*backlight)(bool on);
    void (*run)(void);      // the main thread's loop; returns when the hub should quit
} hub_backend_t;

extern const hub_backend_t hub_backend_fbdev;
extern const hub_backend_t hub_backend_sdl;
extern const hub_backend_t hub_backend_headless;

uint16_t *board_fb(void);
// Touch, from whichever thread reads it; board_touch_read() returns it to LVGL.
void board_touch_set(bool down, int x, int y);

// Linux touch screens (evdev); x/y are mapped into the 800x480 frame.
bool touch_evdev_start(void);

// Turns /sys/class/backlight on or off; false if there is none.
bool backlight_sysfs_init(void);
void backlight_sysfs_set(bool on);
// Sets the level used while the backlight is on, 5-100 %.
void backlight_sysfs_level(int pct);

void hub_request_quit(int code);
int hub_quit_code(void);
bool hub_quitting(void);

void board_set_backend(const hub_backend_t *b);
// fbdev: a touch at (fx, fy), each 0..1 across the panel as it is mounted, into the 800x480 frame.
bool fbdev_map_touch(float fx, float fy, int *x, int *y);
float hub_pixel_aspect(void);   // a panel pixel's width / height (1 when square or unknown)
