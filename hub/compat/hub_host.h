// Run-time settings and helpers shared by the hub's host (Linux / macOS) sources.
// Force-included in every file (see CMakeLists.txt), so it must stay small.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

typedef struct {
    char token[64];
    char hostname[64];
    char tz[64];            // POSIX TZ string; empty = the system's time zone
    char city[64];
    char latitude[24];
    char longitude[24];
    bool fahrenheit;
    bool clock_24h;
    int screen_off_min;

    int port;               // 80 on the Pi
    char backend[16];       // "fbdev", "sdl" or "headless"
    char fbdev[64];         // /dev/fb0
    char touch[128];        // /dev/input/eventN, or "auto"
    int rotate;             // 0, 90, 180 or 270
    float pixel_aspect;     // a panel pixel's width / height; 0 = from the panel's size in mm
    bool touch_swap_xy, touch_invert_x, touch_invert_y;
    char computer[32];      // what the screens call the companion's computer ("Mac")
    char backlight[128];    // "auto", "none" or a /sys/class/backlight/<name> folder
    int window_scale;       // SDL window: 1 or 2
    char state_dir[256];    // where the settings the board keeps (NVS) go
} hub_config_t;

const hub_config_t *hub_cfg(void);

#if !defined(__APPLE__) && !defined(HUB_HAVE_STRLCPY)
size_t strlcpy(char *dst, const char *src, size_t size);
size_t strlcat(char *dst, const char *src, size_t size);
#endif
