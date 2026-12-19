// hub.conf: "key = value" lines, '#' starts a comment, values may be "quoted".
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "esp_log.h"
#include "host.h"

static const char *TAG = "config";
static hub_config_t s_cfg;

const hub_config_t *hub_cfg(void)
{
    return &s_cfg;
}

hub_config_t *hub_cfg_mut(void)
{
    return &s_cfg;
}

static bool parse_bool(const char *v)
{
    return !strcasecmp(v, "y") || !strcasecmp(v, "yes") || !strcasecmp(v, "true") || !strcasecmp(v, "1") ||
           !strcasecmp(v, "on");
}

static void set_defaults(void)
{
    hub_config_t *c = &s_cfg;
    memset(c, 0, sizeof(*c));
    strlcpy(c->token, "change-me", sizeof(c->token));
    strlcpy(c->hostname, "deskhub", sizeof(c->hostname));
    strlcpy(c->city, "Istanbul", sizeof(c->city));
    strlcpy(c->latitude, "41.0082", sizeof(c->latitude));
    strlcpy(c->longitude, "28.9784", sizeof(c->longitude));
    c->clock_24h = true;
    c->port = 80;
#ifdef __APPLE__
    strlcpy(c->backend, "sdl", sizeof(c->backend));
#else
    strlcpy(c->backend, "fbdev", sizeof(c->backend));
#endif
    strlcpy(c->fbdev, "/dev/fb0", sizeof(c->fbdev));
    strlcpy(c->touch, "auto", sizeof(c->touch));
    strlcpy(c->backlight, "auto", sizeof(c->backlight));
    strlcpy(c->computer, "Mac", sizeof(c->computer));
    c->window_scale = 1;
}

#define STR(field)                                                                      \
    if (!strcmp(key, #field)) {                                                         \
        strlcpy(c->field, val, sizeof(c->field));                                       \
        return true;                                                                    \
    }
#define BOOL(field)                                                                     \
    if (!strcmp(key, #field)) {                                                         \
        c->field = parse_bool(val);                                                     \
        return true;                                                                    \
    }
#define INT(field)                                                                      \
    if (!strcmp(key, #field)) {                                                         \
        c->field = atoi(val);                                                           \
        return true;                                                                    \
    }

#define FLOAT(field)                                                                    \
    if (!strcmp(key, #field)) {                                                         \
        c->field = !strcmp(val, "auto") ? 0.0f : (float)atof(val);                      \
        return true;                                                                    \
    }

bool hub_cfg_set(const char *key, const char *val)
{
    hub_config_t *c = &s_cfg;
    STR(token) STR(hostname) STR(tz) STR(city) STR(latitude) STR(longitude)
    BOOL(fahrenheit) BOOL(clock_24h) INT(screen_off_min)
    INT(port) STR(backend) STR(fbdev) STR(touch) INT(rotate) FLOAT(pixel_aspect)
    BOOL(touch_swap_xy) BOOL(touch_invert_x) BOOL(touch_invert_y)
    STR(computer) STR(backlight) INT(window_scale) STR(state_dir)
    return false;
}

static char *trim(char *s)
{
    while (isspace((unsigned char)*s)) s++;
    char *e = s + strlen(s);
    while (e > s && isspace((unsigned char)e[-1])) *--e = 0;
    return s;
}

static bool load_file(const char *path)
{
    FILE *f = fopen(path, "r");
    if (!f) return false;
    char line[512];
    int n = 0;
    while (fgets(line, sizeof(line), f)) {
        n++;
        char *s = trim(line);
        if (!*s || *s == '#' || *s == '[' || *s == ';') continue;
        char *eq = strchr(s, '=');
        if (!eq) {
            ESP_LOGW(TAG, "%s:%d: no '='", path, n);
            continue;
        }
        *eq = 0;
        char *key = trim(s), *val = trim(eq + 1);
        if (*val == '"' || *val == '\'') {
            char q = *val++;
            char *end = strchr(val, q);
            if (end) *end = 0;
        } else {
            char *hash = strchr(val, '#');
            if (hash) *hash = 0;
            val = trim(val);
        }
        if (!hub_cfg_set(key, val)) ESP_LOGW(TAG, "%s:%d: unknown setting %s", path, n, key);
    }
    fclose(f);
    ESP_LOGI(TAG, "read %s", path);
    return true;
}

static void mkdirs(const char *path)
{
    char tmp[256];
    strlcpy(tmp, path, sizeof(tmp));
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

void hub_cfg_load(const char *explicit_path)
{
    set_defaults();
    const char *home = getenv("HOME");
    char user_path[256] = "";
    if (home) snprintf(user_path, sizeof(user_path), "%s/.config/deskhub/hub.conf", home);

    if (explicit_path) {
        if (!load_file(explicit_path)) {
            ESP_LOGE(TAG, "can't read %s: %s", explicit_path, strerror(errno));
            exit(2);
        }
    } else if (getenv("DESKHUB_CONFIG")) {
        load_file(getenv("DESKHUB_CONFIG"));
    } else if (!load_file("/etc/deskhub/hub.conf") && !(user_path[0] && load_file(user_path))) {
        ESP_LOGW(TAG, "no hub.conf found; using defaults (token \"change-me\")");
    }

    hub_config_t *c = &s_cfg;
    if (!c->state_dir[0]) {
        // systemd's StateDirectory=deskhub, else the user's own folder.
        const char *sd = getenv("STATE_DIRECTORY");
        if (sd && *sd) strlcpy(c->state_dir, sd, sizeof(c->state_dir));
        else if (home) snprintf(c->state_dir, sizeof(c->state_dir), "%s/.local/state/deskhub", home);
        else strlcpy(c->state_dir, "/tmp/deskhub", sizeof(c->state_dir));
    }
    mkdirs(c->state_dir);
    if (c->rotate % 90 != 0) c->rotate = 0;
    c->rotate = ((c->rotate % 360) + 360) % 360;
    if (c->pixel_aspect < 0.5f || c->pixel_aspect > 2.0f) c->pixel_aspect = 0.0f;   // auto
    if (c->window_scale < 1 || c->window_scale > 3) c->window_scale = 1;
}
