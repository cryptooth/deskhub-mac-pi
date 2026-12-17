#pragma once

#include "esp_err.h"

// level: 'E', 'W', 'I', 'D'
void hub_log(char level, const char *tag, const char *fmt, ...) __attribute__((format(printf, 3, 4)));

#define ESP_LOGE(tag, ...) hub_log('E', tag, __VA_ARGS__)
#define ESP_LOGW(tag, ...) hub_log('W', tag, __VA_ARGS__)
#define ESP_LOGI(tag, ...) hub_log('I', tag, __VA_ARGS__)
#define ESP_LOGD(tag, ...) hub_log('D', tag, __VA_ARGS__)
#define ESP_LOGV(tag, ...) do { (void)(tag); } while (0)
