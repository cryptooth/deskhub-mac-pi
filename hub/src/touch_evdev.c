// Linux touch screens through evdev (/dev/input/eventN). With touch = "auto" the
// first device that reports absolute X/Y and a touch (the Pi 7" display's
// ft5x06/edt-ft5406, a USB touch panel...) is used.
#ifdef __linux__

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "esp_log.h"
#include "freertos/task.h"
#include "host.h"

static const char *TAG = "touch";

#define BITS_LONG (sizeof(long) * 8)
#define TEST_BIT(bit, arr) ((arr[(bit) / BITS_LONG] >> ((bit) % BITS_LONG)) & 1)

typedef struct {
    int fd;
    int code_x, code_y;
    struct input_absinfo ax, ay;
    char name[128];
    char path[64];
} touch_dev_t;

static bool probe(const char *path, touch_dev_t *t)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    unsigned long abs[(ABS_MAX + BITS_LONG) / BITS_LONG] = {0};
    unsigned long keys[(KEY_MAX + BITS_LONG) / BITS_LONG] = {0};
    unsigned long props[(INPUT_PROP_MAX + BITS_LONG) / BITS_LONG] = {0};
    ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(abs)), abs);
    ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys);
    ioctl(fd, EVIOCGPROP(sizeof(props)), props);
    bool mt = TEST_BIT(ABS_MT_POSITION_X, abs) && TEST_BIT(ABS_MT_POSITION_Y, abs);
    bool st = TEST_BIT(ABS_X, abs) && TEST_BIT(ABS_Y, abs);
    bool touchy = TEST_BIT(BTN_TOUCH, keys) || TEST_BIT(INPUT_PROP_DIRECT, props) || mt;
    if (!(mt || st) || !touchy) {
        close(fd);
        return false;
    }
    t->fd = fd;
    // Single-touch axes when present: every panel driver sends them for the first finger.
    t->code_x = st ? ABS_X : ABS_MT_POSITION_X;
    t->code_y = st ? ABS_Y : ABS_MT_POSITION_Y;
    ioctl(fd, EVIOCGABS(t->code_x), &t->ax);
    ioctl(fd, EVIOCGABS(t->code_y), &t->ay);
    t->name[0] = 0;
    ioctl(fd, EVIOCGNAME(sizeof(t->name)), t->name);
    strlcpy(t->path, path, sizeof(t->path));
    return true;
}

static bool find(touch_dev_t *t)
{
    const char *want = hub_cfg()->touch;
    if (want[0] && strcmp(want, "auto") != 0) return probe(want, t);
    DIR *d = opendir("/dev/input");
    if (!d) return false;
    struct dirent *e;
    char best[64] = "";
    int best_n = 1 << 30;
    while ((e = readdir(d))) {
        int n;
        if (sscanf(e->d_name, "event%d", &n) != 1) continue;
        char path[64];
        snprintf(path, sizeof(path), "/dev/input/%s", e->d_name);
        touch_dev_t probe_t;
        if (probe(path, &probe_t)) {
            close(probe_t.fd);
            if (n < best_n) {
                best_n = n;
                strlcpy(best, path, sizeof(best));
            }
        }
    }
    closedir(d);
    return best[0] && probe(best, t);
}

static float norm(int v, const struct input_absinfo *a)
{
    int span = a->maximum - a->minimum;
    if (span <= 0) return 0;
    float f = (float)(v - a->minimum) / (float)span;
    return f < 0 ? 0 : f > 1 ? 1 : f;
}

static void report(touch_dev_t *t, bool down, int rx, int ry)
{
    const hub_config_t *c = hub_cfg();
    float fx = norm(rx, &t->ax), fy = norm(ry, &t->ay);
    if (c->touch_swap_xy) {
        float tmp = fx;
        fx = fy;
        fy = tmp;
    }
    if (c->touch_invert_x) fx = 1 - fx;
    if (c->touch_invert_y) fy = 1 - fy;
    int x, y;
    if (!fbdev_map_touch(fx, fy, &x, &y)) {
        x = (int)(fx * 799);
        y = (int)(fy * 479);
    }
    board_touch_set(down, x, y);
}

static void touch_task(void *arg)
{
    (void)arg;
    for (;;) {
        touch_dev_t t;
        if (!find(&t)) {
            vTaskDelay(5000);   // plugged in later, or no permission yet
            continue;
        }
        ESP_LOGI(TAG, "%s (%s), x %d..%d, y %d..%d", t.path, t.name, t.ax.minimum, t.ax.maximum, t.ay.minimum,
                 t.ay.maximum);
        int x = 0, y = 0;
        bool down = false, slot0 = true;
        struct input_event ev[64];
        for (;;) {
            ssize_t n = read(t.fd, ev, sizeof(ev));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            for (size_t i = 0; i < (size_t)n / sizeof(ev[0]); i++) {
                struct input_event *e = &ev[i];
                if (e->type == EV_ABS) {
                    if (e->code == ABS_MT_SLOT) slot0 = e->value == 0;
                    else if (e->code == t.code_x && (t.code_x == ABS_X || slot0)) x = e->value;
                    else if (e->code == t.code_y && (t.code_y == ABS_Y || slot0)) y = e->value;
                    else if (e->code == ABS_MT_TRACKING_ID && slot0) down = e->value >= 0;
                } else if (e->type == EV_KEY && (e->code == BTN_TOUCH || e->code == BTN_LEFT)) {
                    down = e->value != 0;
                } else if (e->type == EV_SYN && e->code == SYN_REPORT) {
                    report(&t, down, x, y);
                }
            }
        }
        ESP_LOGW(TAG, "%s went away", t.path);
        board_touch_set(false, 0, 0);
        close(t.fd);
        vTaskDelay(1000);
    }
}

bool touch_evdev_start(void)
{
    return xTaskCreate(touch_task, "touch", 8192, NULL, 5, NULL) == pdPASS;
}

// ---- backlight -------------------------------------------------------------

static char s_bl[160];
static int s_bl_max = -1;
static int s_bl_state = -1;   // 1 = found, 0 = none
static int s_bl_pct = 100;    // level while on
static bool s_bl_on = true;

static bool write_int(const char *dir, const char *file, int v)
{
    char p[256];
    snprintf(p, sizeof(p), "%s/%s", dir, file);
    FILE *f = fopen(p, "w");
    if (!f) return false;
    bool ok = fprintf(f, "%d\n", v) > 0;
    return fclose(f) == 0 && ok;
}

static int read_int(const char *dir, const char *file)
{
    char p[256];
    snprintf(p, sizeof(p), "%s/%s", dir, file);
    FILE *f = fopen(p, "r");
    int v = -1;
    if (f) {
        if (fscanf(f, "%d", &v) != 1) v = -1;
        fclose(f);
    }
    return v;
}

bool backlight_sysfs_init(void)
{
    if (s_bl_state >= 0) return s_bl_state == 1;
    const char *want = hub_cfg()->backlight;
    s_bl_state = 0;
    if (!strcmp(want, "none")) return false;
    if (strcmp(want, "auto") != 0) {
        strlcpy(s_bl, want, sizeof(s_bl));
    } else {
        DIR *d = opendir("/sys/class/backlight");
        struct dirent *e;
        while (d && (e = readdir(d))) {
            if (e->d_name[0] == '.') continue;
            snprintf(s_bl, sizeof(s_bl), "/sys/class/backlight/%s", e->d_name);
            break;
        }
        if (d) closedir(d);
    }
    if (!s_bl[0]) return false;
    s_bl_max = read_int(s_bl, "max_brightness");
    s_bl_state = 1;
    ESP_LOGI(TAG, "backlight %s (max %d)", s_bl, s_bl_max);
    return true;
}

void backlight_sysfs_set(bool on)
{
    if (!backlight_sysfs_init()) return;
    // bl_power: 0 = on, 4 = off. Some drivers only honour brightness.
    s_bl_on = on;
    bool ok = write_int(s_bl, "bl_power", on ? 0 : 4);
    if (s_bl_max > 0) {
        int level = s_bl_max * s_bl_pct / 100;
        if (level < 1) level = 1;
        if (on) ok = write_int(s_bl, "brightness", level) || ok;
        if (!on && !ok) ok = write_int(s_bl, "brightness", 0);
    }
    if (!ok) ESP_LOGW(TAG, "can't write %s (permissions?)", s_bl);
}

void backlight_sysfs_level(int pct)
{
    s_bl_pct = pct < 5 ? 5 : pct > 100 ? 100 : pct;
    if (!backlight_sysfs_init() || s_bl_max <= 0 || !s_bl_on) return;
    int level = s_bl_max * s_bl_pct / 100;
    if (!write_int(s_bl, "brightness", level < 1 ? 1 : level)) ESP_LOGW(TAG, "can't write %s (permissions?)", s_bl);
}

#endif  // __linux__
