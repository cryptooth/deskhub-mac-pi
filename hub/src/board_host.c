// board.h for Linux / macOS: an 800x480 RGB565 frame in memory, shown by a backend
// (fbdev on the Raspberry Pi, an SDL window on a Mac, or nothing).
#include "board.h"

#include <pthread.h>
#include <stdarg.h>
#include <string.h>

#include "esp_lcd_panel_ops.h"
#include "esp_lcd_panel_rgb.h"
#include "esp_log.h"
#include "freertos/task.h"
#include "host.h"

static const char *TAG = "board";

static uint16_t s_fb[BOARD_WIDTH * BOARD_HEIGHT];
static const hub_backend_t *s_backend;
static pthread_mutex_t s_touch_lock = PTHREAD_MUTEX_INITIALIZER;
static bool s_down;
static uint16_t s_x, s_y;

uint16_t *board_fb(void)
{
    return s_fb;
}

void board_set_backend(const hub_backend_t *b)
{
    s_backend = b;
}

esp_err_t board_init(void)
{
    if (!s_backend || !s_backend->init()) {
        ESP_LOGE(TAG, "screen backend %s failed to start", s_backend ? s_backend->name : "(none)");
        return ESP_FAIL;
    }
    ESP_LOGI(TAG, "screen: %s", s_backend->name);
    return ESP_OK;
}

esp_lcd_panel_handle_t board_panel(void)
{
    return (esp_lcd_panel_handle_t)s_fb;
}

void board_backlight(bool on)
{
    if (s_backend && s_backend->backlight) s_backend->backlight(on);
}

void board_touch_set(bool down, int x, int y)
{
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x >= BOARD_WIDTH) x = BOARD_WIDTH - 1;
    if (y >= BOARD_HEIGHT) y = BOARD_HEIGHT - 1;
    pthread_mutex_lock(&s_touch_lock);
    s_down = down;
    s_x = (uint16_t)x;
    s_y = (uint16_t)y;
    pthread_mutex_unlock(&s_touch_lock);
}

bool board_touch_read(uint16_t *x, uint16_t *y)
{
    pthread_mutex_lock(&s_touch_lock);
    bool down = s_down;
    *x = s_x;
    *y = s_y;
    pthread_mutex_unlock(&s_touch_lock);
    return down;
}

esp_err_t esp_lcd_panel_draw_bitmap(esp_lcd_panel_handle_t panel, int x_start, int y_start, int x_end, int y_end,
                                    const void *color_data)
{
    (void)panel;
    const uint16_t *src = color_data;
    int w = x_end - x_start;
    for (int y = y_start; y < y_end; y++) {
        memcpy(s_fb + (size_t)y * BOARD_WIDTH + x_start, src, (size_t)w * 2);
        src += w;
    }
    if (s_backend && s_backend->present) s_backend->present(x_start, y_start, x_end - 1, y_end - 1);
    return ESP_OK;
}

esp_err_t esp_lcd_rgb_panel_get_frame_buffer(esp_lcd_panel_handle_t panel, unsigned int fb_num, void **fb0, ...)
{
    (void)panel;
    (void)fb_num;
    *fb0 = s_fb;
    return ESP_OK;
}

// ---- headless: no screen (CI, or a hub only reached through /screenshot and /tap)

static bool headless_init(void)
{
    return true;
}

static void headless_run(void)
{
    while (!hub_quitting()) vTaskDelay(200);
}

const hub_backend_t hub_backend_headless = {
    .name = "headless",
    .init = headless_init,
    .run = headless_run,
};
