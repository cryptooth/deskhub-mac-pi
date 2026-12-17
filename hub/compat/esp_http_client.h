// esp_http_client on top of libcurl: open() runs the whole request, read() hands out the body.
#pragma once

#include <stdbool.h>
#include "esp_err.h"

typedef struct hub_http_client *esp_http_client_handle_t;

typedef struct {
    const char *url;
    void *crt_bundle_attach;
    int timeout_ms;
    int buffer_size;
} esp_http_client_config_t;

esp_http_client_handle_t esp_http_client_init(const esp_http_client_config_t *cfg);
esp_err_t esp_http_client_open(esp_http_client_handle_t c, int write_len);
long long esp_http_client_fetch_headers(esp_http_client_handle_t c);
int esp_http_client_get_status_code(esp_http_client_handle_t c);
int esp_http_client_read(esp_http_client_handle_t c, char *buf, int len);
esp_err_t esp_http_client_cleanup(esp_http_client_handle_t c);
