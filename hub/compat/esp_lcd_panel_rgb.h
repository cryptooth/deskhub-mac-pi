#pragma once

#include "esp_err.h"
#include "esp_lcd_types.h"

// The hub's 800x480 RGB565 frame (what /screenshot reads).
esp_err_t esp_lcd_rgb_panel_get_frame_buffer(esp_lcd_panel_handle_t panel, unsigned int fb_num, void **fb0, ...);
