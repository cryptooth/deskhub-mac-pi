#pragma once

#include "esp_err.h"

// Restarts the hub program (the service manager or a re-exec brings it back).
void esp_restart(void) __attribute__((noreturn));
