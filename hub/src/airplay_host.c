// What the AirPlay speaker is playing, for the Media page and Home: title, artist,
// album, cover and progress from Shairport Sync's D-Bus RemoteControl interface,
// polled once a second through busctl. The buttons on the board then go to the
// phone or Mac that is playing (play/pause, next, previous) instead of the computer.
//
// The cover is a JPEG or PNG file Shairport Sync caches; it is decoded here (with
// the TJpgDec and LodePNG copies inside LVGL), cropped square and scaled to 280 x 280
// RGB565, like the companion's covers. The cache must be outside /tmp, which the
// hub's service can't see: setup-sound.sh puts it in /var/cache/shairport-sync.
#include "board.h"

#ifdef __linux__
#include <fcntl.h>
#include <pthread.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "cJSON.h"
#include "display.h"
#include "esp_log.h"
#include "hub_model.h"
#include "lvgl.h"
#include "src/libs/lodepng/lodepng.h"
#include "src/libs/tjpgd/tjpgd.h"
#include "ui.h"

static const char *TAG = "airplay";
extern char **environ;

#define ART 280
#define BUSCTL "/usr/bin/busctl"

static pthread_mutex_t s_cmd_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_cmd_cond = PTHREAD_COND_INITIALIZER;
static char s_cmd[16];   // a button press waiting for the poll thread

static int run(char *const argv[], char *out, size_t n)
{
    int fds[2];
    if (out && pipe(fds) != 0) return -1;
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    if (out) {
        posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
        posix_spawn_file_actions_addclose(&fa, fds[0]);
    }
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    pid_t pid;
    int rc = posix_spawn(&pid, argv[0], &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    if (out) {
        close(fds[1]);
        size_t got = 0;
        ssize_t r;
        while (rc == 0 && (r = read(fds[0], out + got, n - 1 - got)) > 0) {
            got += (size_t)r;
            if (got + 1 >= n) break;
        }
        out[got] = 0;
        close(fds[0]);
    }
    if (rc != 0) return -1;
    int st;
    if (waitpid(pid, &st, 0) < 0) return -1;
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

// ---- cover art ------------------------------------------------------------------

typedef struct {
    const uint8_t *src;
    size_t len, at;
    uint8_t *rgb;   // w x h RGB888
    int w;
} jpg_t;

static size_t jpg_in(JDEC *jd, uint8_t *buf, size_t n)
{
    jpg_t *j = jd->device;
    if (n > j->len - j->at) n = j->len - j->at;
    if (buf) memcpy(buf, j->src + j->at, n);
    j->at += n;
    return n;
}

static int jpg_out(JDEC *jd, void *bitmap, JRECT *r)
{
    jpg_t *j = jd->device;
    const uint8_t *p = bitmap;
    // LVGL's copy of TJpgDec writes each pixel as B, G, R (see tjpgd.c mcu_output),
    // not the R, G, B of upstream TJpgDec: swap back, or red covers show blue.
    for (int y = r->top; y <= r->bottom; y++) {
        int n = r->right - r->left + 1;
        uint8_t *d = j->rgb + ((size_t)y * j->w + r->left) * 3;
        for (int x = 0; x < n; x++, p += 3, d += 3) {
            d[0] = p[2];
            d[1] = p[1];
            d[2] = p[0];
        }
    }
    return 1;
}

// JPEG or PNG bytes to RGB888 (malloc'd), or NULL.
static uint8_t *decode(const uint8_t *data, size_t len, unsigned *w, unsigned *h)
{
    if (len > 8 && !memcmp(data, "\x89PNG", 4)) {
        unsigned char *out = NULL;
        if (lodepng_decode24(&out, w, h, data, len) != 0) {
            lv_free(out);   // LodePNG allocates with lv_malloc
            return NULL;
        }
        uint8_t *copy = malloc((size_t)*w * *h * 3);   // to free() like the JPEG path
        if (copy) memcpy(copy, out, (size_t)*w * *h * 3);
        lv_free(out);   // LodePNG allocates with lv_malloc
        return copy;
    }
    if (len > 3 && data[0] == 0xFF && data[1] == 0xD8) {
        static uint8_t pool[4096];
        JDEC jd;
        jpg_t j = {.src = data, .len = len};
        if (jd_prepare(&jd, jpg_in, pool, sizeof(pool), &j) != JDR_OK) return NULL;
        if (jd.width > 4000 || jd.height > 4000) return NULL;
        j.w = jd.width;
        j.rgb = calloc((size_t)jd.width * jd.height, 3);
        if (!j.rgb) return NULL;
        if (jd_decomp(&jd, jpg_out, 0) != JDR_OK) {   // e.g. a progressive JPEG
            free(j.rgb);
            return NULL;
        }
        *w = jd.width;
        *h = jd.height;
        return j.rgb;
    }
    return NULL;
}

// Centre square, box-averaged down (or sampled up) to ART x ART RGB565.
static void to_cover(const uint8_t *rgb, unsigned w, unsigned h, uint16_t *out)
{
    unsigned side = w < h ? w : h, x0 = (w - side) / 2, y0 = (h - side) / 2;
    for (int oy = 0; oy < ART; oy++) {
        unsigned sy0 = y0 + (unsigned)oy * side / ART, sy1 = y0 + (unsigned)(oy + 1) * side / ART;
        if (sy1 <= sy0) sy1 = sy0 + 1;
        for (int ox = 0; ox < ART; ox++) {
            unsigned sx0 = x0 + (unsigned)ox * side / ART, sx1 = x0 + (unsigned)(ox + 1) * side / ART;
            if (sx1 <= sx0) sx1 = sx0 + 1;
            unsigned r = 0, g = 0, b = 0, n = 0;
            for (unsigned y = sy0; y < sy1; y++) {
                const uint8_t *p = rgb + ((size_t)y * w + sx0) * 3;
                for (unsigned x = sx0; x < sx1; x++, p += 3, n++) {
                    r += p[0];
                    g += p[1];
                    b += p[2];
                }
            }
            r /= n;
            g /= n;
            b /= n;
            out[oy * ART + ox] = (uint16_t)((r >> 3) << 11 | (g >> 2) << 5 | (b >> 3));
        }
    }
}

static uint32_t hash(const char *s)
{
    uint32_t h = 2166136261u;
    while (*s) h = (h ^ (uint8_t)*s++) * 16777619u;
    return h ? h : 1;
}

// Loads a file:// cover into the UI; returns its id, or 0.
static uint32_t load_cover(const char *url)
{
    if (strncmp(url, "file://", 7) != 0) return 0;
    const char *path = url + 7;
    FILE *f = fopen(path, "rb");
    if (!f) {
        ESP_LOGW(TAG, "can't read cover %s", path);
        return 0;
    }
    struct stat st;
    uint8_t *data = NULL;
    size_t len = 0;
    if (fstat(fileno(f), &st) == 0 && st.st_size > 0 && st.st_size < 8 * 1024 * 1024) {
        data = malloc((size_t)st.st_size);
        if (data) len = fread(data, 1, (size_t)st.st_size, f);
    }
    fclose(f);
    unsigned w = 0, h = 0;
    uint8_t *rgb = data ? decode(data, len, &w, &h) : NULL;
    free(data);
    if (!rgb) {
        ESP_LOGW(TAG, "can't decode cover %s", path);
        return 0;
    }
    static uint16_t px[ART * ART];
    to_cover(rgb, w, h, px);
    free(rgb);
    uint32_t id = hash(url);
    display_lock();
    ui_set_airplay_art(id, ART, ART, (const uint8_t *)px);
    display_unlock();
    return id;
}

// ---- polling ----------------------------------------------------------------------

static const char *str_of(const cJSON *dict, const char *key)
{
    const cJSON *v = cJSON_GetObjectItemCaseSensitive(cJSON_GetObjectItemCaseSensitive(dict, key), "data");
    if (cJSON_IsString(v)) return v->valuestring;
    if (cJSON_IsArray(v) && cJSON_IsString(cJSON_GetArrayItem(v, 0))) return cJSON_GetArrayItem(v, 0)->valuestring;
    return "";
}

static void *poller(void *arg)
{
    (void)arg;
    static char buf[16384];
    char *argv[] = {BUSCTL, "--system", "--json=short", "call", "org.gnome.ShairportSync",
                    "/org/gnome/ShairportSync", "org.freedesktop.DBus.Properties", "GetAll", "s",
                    "org.gnome.ShairportSync.RemoteControl", NULL};
    bool shown = false;
    char last_art[512] = "", last_prog[64] = "";
    uint32_t art_id = 0;
    double pos0 = 0;
    time_t t0 = 0;
    hub_media_t last = {0};
    for (;;) {
        char cmd[16];
        pthread_mutex_lock(&s_cmd_lock);
        strlcpy(cmd, s_cmd, sizeof(cmd));
        s_cmd[0] = 0;
        pthread_mutex_unlock(&s_cmd_lock);
        if (cmd[0]) {
            const char *method = !strcmp(cmd, "next") ? "Next" : !strcmp(cmd, "prev") ? "Previous" : "PlayPause";
            char *c[] = {BUSCTL, "--system", "call", "org.gnome.ShairportSync", "/org/gnome/ShairportSync",
                         "org.gnome.ShairportSync.RemoteControl", (char *)method, NULL};
            if (run(c, NULL, 0) != 0) ESP_LOGW(TAG, "%s failed (the sender may not take remote control)", method);
        }

        hub_media_t m = {0};
        bool present = false;
        cJSON *root = run(argv, buf, sizeof(buf)) == 0 ? cJSON_Parse(buf) : NULL;
        const cJSON *props = cJSON_GetArrayItem(cJSON_GetObjectItemCaseSensitive(root, "data"), 0);
        if (props) {
            const char *client = str_of(props, "Client"), *state = str_of(props, "PlayerState");
            const cJSON *md =
                cJSON_GetObjectItemCaseSensitive(cJSON_GetObjectItemCaseSensitive(props, "Metadata"), "data");
            present = client[0] != 0;
            if (present) {
                m.active = true;
                m.playing = !strcmp(state, "Playing");
                strlcpy(m.title, str_of(md, "xesam:title"), sizeof(m.title));
                strlcpy(m.artist, str_of(md, "xesam:artist"), sizeof(m.artist));
                strlcpy(m.album, str_of(md, "xesam:album"), sizeof(m.album));
                strlcpy(m.source, "AirPlay", sizeof(m.source));
                m.no_controls = !cJSON_IsTrue(
                    cJSON_GetObjectItemCaseSensitive(cJSON_GetObjectItemCaseSensitive(props, "Available"), "data"));

                // "start/now/end" RTP frames (44.1 kHz), sent when a song starts, pauses or seeks.
                const char *prog = str_of(props, "ProgressString");
                unsigned long s0, s1, s2;
                if (sscanf(prog, "%lu/%lu/%lu", &s0, &s1, &s2) == 3) {
                    uint32_t dur = (uint32_t)s2 - (uint32_t)s0, at = (uint32_t)s1 - (uint32_t)s0;
                    if (dur > 0 && dur < 44100u * 4 * 3600) {
                        m.dur = (int)(dur / 44100);
                        if (strcmp(prog, last_prog) != 0) {
                            strlcpy(last_prog, prog, sizeof(last_prog));
                            pos0 = at / 44100.0;
                            t0 = time(NULL);
                        } else if (!last.playing && m.playing) {
                            t0 = time(NULL);   // resumed: count on from where it stopped
                        } else if (!m.playing && last.playing) {
                            pos0 += difftime(time(NULL), t0);
                            t0 = time(NULL);
                        }
                        double p = pos0 + (m.playing ? difftime(time(NULL), t0) : 0);
                        m.pos = p < 0 ? 0 : p > m.dur ? m.dur : (int)p;
                    }
                }

                const char *art = str_of(md, "mpris:artUrl");
                if (strcmp(art, last_art) != 0) {
                    strlcpy(last_art, art, sizeof(last_art));
                    art_id = art[0] ? load_cover(art) : 0;
                }
                m.art_id = art_id;
            }
        }
        cJSON_Delete(root);

        if (present && (!shown || memcmp(&m, &last, sizeof(m)) != 0)) {
            if (!shown || strcmp(m.title, last.title) != 0)
                ESP_LOGI(TAG, "%s: %s - %s", m.playing ? "playing" : "paused", m.artist, m.title);
            display_lock();
            ui_set_airplay(&m);
            display_unlock();
            shown = true;
        } else if (!present && shown) {
            ESP_LOGI(TAG, "session ended");
            display_lock();
            ui_set_airplay(NULL);
            display_unlock();
            shown = false;
            last_art[0] = last_prog[0] = 0;
            art_id = 0;
        }
        last = m;
        // A second, or less when a button is pressed.
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += 1;
        pthread_mutex_lock(&s_cmd_lock);
        while (!s_cmd[0] && pthread_cond_timedwait(&s_cmd_cond, &s_cmd_lock, &until) == 0) {
        }
        pthread_mutex_unlock(&s_cmd_lock);
    }
    return NULL;
}

void board_airplay_start(void)
{
    static bool started;
    if (started || access(BUSCTL, X_OK) != 0 || access("/etc/shairport-sync.conf", R_OK) != 0) return;
    pthread_t t;
    started = pthread_create(&t, NULL, poller, NULL) == 0;
    if (started) pthread_detach(t);
}

void board_airplay_command(const char *cmd)
{
    pthread_mutex_lock(&s_cmd_lock);
    strlcpy(s_cmd, cmd, sizeof(s_cmd));
    pthread_cond_signal(&s_cmd_cond);
    pthread_mutex_unlock(&s_cmd_lock);
}

#else

void board_airplay_start(void)
{
}

void board_airplay_command(const char *cmd)
{
    (void)cmd;
}
#endif
