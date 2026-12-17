// esp_http_client on libcurl (weather.c's Open-Meteo request).
#include "esp_http_client.h"

#include <curl/curl.h>
#include <stdlib.h>
#include <string.h>

struct hub_http_client {
    char *url;
    long timeout_ms;
    long status;
    char *body;
    size_t len, cap, pos;
};

static size_t on_data(char *p, size_t size, size_t n, void *arg)
{
    struct hub_http_client *c = arg;
    size_t add = size * n;
    if (c->len + add + 1 > c->cap) {
        size_t cap = (c->len + add + 1) * 2;
        char *b = realloc(c->body, cap);
        if (!b) return 0;
        c->body = b;
        c->cap = cap;
    }
    memcpy(c->body + c->len, p, add);
    c->len += add;
    return add;
}

esp_http_client_handle_t esp_http_client_init(const esp_http_client_config_t *cfg)
{
    static int global;
    if (!global) global = curl_global_init(CURL_GLOBAL_DEFAULT) == 0;
    struct hub_http_client *c = calloc(1, sizeof(*c));
    if (!c) return NULL;
    c->url = strdup(cfg->url);
    c->timeout_ms = cfg->timeout_ms ? cfg->timeout_ms : 10000;
    return c;
}

esp_err_t esp_http_client_open(esp_http_client_handle_t c, int write_len)
{
    (void)write_len;
    CURL *h = curl_easy_init();
    if (!h) return ESP_FAIL;
    curl_easy_setopt(h, CURLOPT_URL, c->url);
    curl_easy_setopt(h, CURLOPT_TIMEOUT_MS, c->timeout_ms);
    curl_easy_setopt(h, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(h, CURLOPT_USERAGENT, "deskhub-hub");
    curl_easy_setopt(h, CURLOPT_ACCEPT_ENCODING, "");
    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, on_data);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, c);
    CURLcode rc = curl_easy_perform(h);
    if (rc == CURLE_OK) curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, &c->status);
    curl_easy_cleanup(h);
    return rc == CURLE_OK ? ESP_OK : ESP_FAIL;
}

long long esp_http_client_fetch_headers(esp_http_client_handle_t c)
{
    return (long long)c->len;
}

int esp_http_client_get_status_code(esp_http_client_handle_t c)
{
    return (int)c->status;
}

int esp_http_client_read(esp_http_client_handle_t c, char *buf, int len)
{
    size_t left = c->len - c->pos;
    size_t n = left < (size_t)len ? left : (size_t)len;
    memcpy(buf, c->body + c->pos, n);
    c->pos += n;
    return (int)n;
}

esp_err_t esp_http_client_cleanup(esp_http_client_handle_t c)
{
    free(c->url);
    free(c->body);
    free(c);
    return ESP_OK;
}
