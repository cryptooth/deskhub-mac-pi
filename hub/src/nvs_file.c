// NVS as a small text file (<state_dir>/settings.txt): one "namespace key hex" line per value.
// The board keeps its page order, navigation side, home layout and night mode here.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_log.h"
#include "host.h"
#include "nvs.h"
#include "nvs_flash.h"

static const char *TAG = "nvs";

typedef struct entry {
    char ns[16];
    char key[16];
    size_t len;
    uint8_t *data;
    struct entry *next;
} entry_t;

static entry_t *s_head;
static pthread_mutex_t s_lock = PTHREAD_MUTEX_INITIALIZER;
static char s_ns[8][16];    // handle - 1 -> namespace
static int s_ns_count;

static void path(char *buf, size_t n)
{
    snprintf(buf, n, "%s/settings.txt", hub_cfg()->state_dir);
}

static entry_t *find(const char *ns, const char *key)
{
    for (entry_t *e = s_head; e; e = e->next) {
        if (!strcmp(e->ns, ns) && !strcmp(e->key, key)) return e;
    }
    return NULL;
}

static void put(const char *ns, const char *key, const void *data, size_t len)
{
    entry_t *e = find(ns, key);
    if (!e) {
        e = calloc(1, sizeof(*e));
        strlcpy(e->ns, ns, sizeof(e->ns));
        strlcpy(e->key, key, sizeof(e->key));
        e->next = s_head;
        s_head = e;
    }
    free(e->data);
    e->data = malloc(len ? len : 1);
    memcpy(e->data, data, len);
    e->len = len;
}

esp_err_t nvs_flash_init(void)
{
    char p[300];
    path(p, sizeof(p));
    FILE *f = fopen(p, "r");
    if (!f) return ESP_OK;
    char ns[64], key[64];
    static char hex[200000];
    pthread_mutex_lock(&s_lock);
    while (fscanf(f, "%63s %63s %199999s", ns, key, hex) == 3) {
        size_t n = strlen(hex) / 2;
        uint8_t *buf = malloc(n ? n : 1);
        for (size_t i = 0; i < n; i++) {
            unsigned v;
            sscanf(hex + 2 * i, "%2x", &v);
            buf[i] = (uint8_t)v;
        }
        if (strlen(ns) < 16 && strlen(key) < 16) put(ns, key, buf, n);
        free(buf);
    }
    pthread_mutex_unlock(&s_lock);
    fclose(f);
    return ESP_OK;
}

esp_err_t nvs_flash_erase(void)
{
    char p[300];
    path(p, sizeof(p));
    remove(p);
    return ESP_OK;
}

esp_err_t nvs_open(const char *ns, nvs_open_mode_t mode, nvs_handle_t *out)
{
    (void)mode;
    pthread_mutex_lock(&s_lock);
    int i;
    for (i = 0; i < s_ns_count; i++) {
        if (!strcmp(s_ns[i], ns)) break;
    }
    if (i == s_ns_count) {
        if (s_ns_count >= 8 || strlen(ns) >= 16) {
            pthread_mutex_unlock(&s_lock);
            return ESP_ERR_INVALID_ARG;
        }
        strlcpy(s_ns[s_ns_count++], ns, 16);
    }
    pthread_mutex_unlock(&s_lock);
    *out = (nvs_handle_t)(i + 1);
    return ESP_OK;
}

void nvs_close(nvs_handle_t h)
{
    (void)h;
}

esp_err_t nvs_commit(nvs_handle_t h)
{
    (void)h;
    char p[300], tmp[310];
    path(p, sizeof(p));
    snprintf(tmp, sizeof(tmp), "%s.tmp", p);
    pthread_mutex_lock(&s_lock);
    FILE *f = fopen(tmp, "w");
    if (!f) {
        pthread_mutex_unlock(&s_lock);
        ESP_LOGW(TAG, "can't write %s", tmp);
        return ESP_FAIL;
    }
    for (entry_t *e = s_head; e; e = e->next) {
        fprintf(f, "%s %s ", e->ns, e->key);
        if (!e->len) fputs("-", f);
        for (size_t i = 0; i < e->len; i++) fprintf(f, "%02x", e->data[i]);
        fputc('\n', f);
    }
    bool ok = fclose(f) == 0 && rename(tmp, p) == 0;
    pthread_mutex_unlock(&s_lock);
    return ok ? ESP_OK : ESP_FAIL;
}

static const char *ns_of(nvs_handle_t h)
{
    return h >= 1 && (int)h <= s_ns_count ? s_ns[h - 1] : "";
}

static esp_err_t get(nvs_handle_t h, const char *key, void *out, size_t *len, bool exact)
{
    pthread_mutex_lock(&s_lock);
    entry_t *e = find(ns_of(h), key);
    esp_err_t err = ESP_OK;
    if (!e) {
        err = ESP_ERR_NVS_NOT_FOUND;
    } else if (exact && e->len != *len) {
        err = ESP_ERR_INVALID_SIZE;   // stored as a different type
    } else if (!out) {
        *len = e->len;
    } else if (*len < e->len) {
        err = ESP_ERR_INVALID_SIZE;
    } else {
        memcpy(out, e->data, e->len);
        *len = e->len;
    }
    pthread_mutex_unlock(&s_lock);
    return err;
}

static esp_err_t set(nvs_handle_t h, const char *key, const void *v, size_t len)
{
    if (strlen(key) >= 16) return ESP_ERR_INVALID_ARG;
    pthread_mutex_lock(&s_lock);
    put(ns_of(h), key, v, len);
    pthread_mutex_unlock(&s_lock);
    return ESP_OK;
}

#define NUM(suffix, type)                                                               \
    esp_err_t nvs_get_##suffix(nvs_handle_t h, const char *key, type *out)              \
    {                                                                                   \
        size_t len = sizeof(type);                                                      \
        return get(h, key, out, &len, true);                                            \
    }                                                                                   \
    esp_err_t nvs_set_##suffix(nvs_handle_t h, const char *key, type v)                 \
    {                                                                                   \
        return set(h, key, &v, sizeof(v));                                             \
    }
NUM(i16, int16_t)
NUM(u8, uint8_t)
NUM(u16, uint16_t)
NUM(u32, uint32_t)

esp_err_t nvs_get_str(nvs_handle_t h, const char *key, char *out, size_t *len)
{
    return get(h, key, out, len, false);
}

esp_err_t nvs_set_str(nvs_handle_t h, const char *key, const char *v)
{
    return set(h, key, v, strlen(v) + 1);
}

esp_err_t nvs_get_blob(nvs_handle_t h, const char *key, void *out, size_t *len)
{
    return get(h, key, out, len, false);
}

esp_err_t nvs_set_blob(nvs_handle_t h, const char *key, const void *v, size_t len)
{
    return set(h, key, v, len);
}
