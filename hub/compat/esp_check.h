#pragma once

#include "esp_err.h"
#include "esp_log.h"

#define ESP_RETURN_ON_ERROR(x, tag, msg)                                                \
    do {                                                                                \
        esp_err_t err_rc_ = (x);                                                        \
        if (err_rc_ != ESP_OK) {                                                        \
            ESP_LOGE(tag, "%s: %s", msg, esp_err_to_name(err_rc_));                     \
            return err_rc_;                                                             \
        }                                                                               \
    } while (0)
