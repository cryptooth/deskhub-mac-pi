#pragma once

#include <stdint.h>

// Microseconds since the hub started (monotonic clock).
int64_t esp_timer_get_time(void);
