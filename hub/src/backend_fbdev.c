// Linux framebuffer screen (/dev/fb0), for the Raspberry Pi 7" display and any
// other panel the kernel shows as a framebuffer. The 800x480 frame is rotated
// (rotate = 0/90/180/270) and scaled to fit, centred, when the panel differs.
#ifdef __linux__

#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/kd.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "board.h"
#include "esp_log.h"
#include "freertos/task.h"
#include "host.h"

static const char *TAG = "fbdev";

#define LW BOARD_WIDTH
#define LH BOARD_HEIGHT

static uint8_t *s_mem;
static size_t s_mem_len;
static int s_pw, s_ph, s_bpp, s_stride;
static struct fb_var_screeninfo s_var;
static int s_rot;
static int s_rw, s_rh;          // the frame's size once rotated
static float s_sx, s_sy;        // frame -> panel scale, per axis (panels with non-square pixels)
static int s_ox, s_oy;          // where the scaled frame starts on the panel
static int s_dw, s_dh;          // the scaled frame's size on the panel
static int *s_col_r, *s_row_r;  // panel column/row -> rotated frame column/row
static uint8_t *s_col_w;        // weight (0..255) of the next frame column, for smooth horizontal scaling
static bool s_identity;
static bool s_on = true;
static int s_tty = -1;

static void restore_tty(void)
{
    if (s_tty >= 0) {
        ioctl(s_tty, KDSETMODE, KD_TEXT);
        close(s_tty);
        s_tty = -1;
    }
}

// Keep the text console (and its cursor) from drawing over the hub.
static void claim_tty(void)
{
    const char *ttys[] = {"/dev/tty0", "/dev/tty1", "/dev/tty"};
    for (int i = 0; i < 3 && s_tty < 0; i++) {
        int fd = open(ttys[i], O_RDWR | O_CLOEXEC);
        if (fd < 0) fd = open(ttys[i], O_WRONLY | O_CLOEXEC);   // tty group: write only
        if (fd < 0) continue;
        if (ioctl(fd, KDSETMODE, KD_GRAPHICS) == 0) {
            s_tty = fd;
            atexit(restore_tty);
        } else {
            close(fd);
        }
    }
    if (s_tty < 0) ESP_LOGW(TAG, "can't switch the console to graphics mode; its cursor may show");
}

static inline uint32_t pack(uint16_t c)
{
    uint32_t r = (c >> 11) & 0x1f, g = (c >> 5) & 0x3f, b = c & 0x1f;
    r = (r << 3) | (r >> 2);
    g = (g << 2) | (g >> 4);
    b = (b << 3) | (b >> 2);
    return (r >> (8 - s_var.red.length)) << s_var.red.offset | (g >> (8 - s_var.green.length)) << s_var.green.offset |
           (b >> (8 - s_var.blue.length)) << s_var.blue.offset;
}

// a + (b - a) * w / 255, per RGB565 channel.
static inline uint16_t blend565(uint16_t a, uint16_t b, unsigned w)
{
    unsigned ra = a >> 11, ga = (a >> 5) & 63, ba = a & 31;
    unsigned rb = b >> 11, gb = (b >> 5) & 63, bb = b & 31;
    unsigned r = (ra * (255 - w) + rb * w + 127) / 255;
    unsigned g = (ga * (255 - w) + gb * w + 127) / 255;
    unsigned bl = (ba * (255 - w) + bb * w + 127) / 255;
    return (uint16_t)(r << 11 | g << 5 | bl);
}

static inline void put(uint8_t *dst, uint16_t c)
{
    if (!s_on) c = 0;
    if (s_bpp == 16) {
        if (s_var.red.offset == 11 && s_var.green.length == 6) *(uint16_t *)dst = c;
        else *(uint16_t *)dst = (uint16_t)pack(c);
    } else if (s_bpp == 32) {
        *(uint32_t *)dst = pack(c) | (s_var.transp.length ? 0xffu << s_var.transp.offset : 0);
    } else if (s_bpp == 24) {
        uint32_t v = pack(c);
        dst[0] = v;
        dst[1] = v >> 8;
        dst[2] = v >> 16;
    }
}

// Rotated-frame point -> 800x480 frame point.
static inline void unrotate(int rx, int ry, int *lx, int *ly)
{
    switch (s_rot) {
    case 90: *lx = ry; *ly = LH - 1 - rx; break;
    case 180: *lx = LW - 1 - rx; *ly = LH - 1 - ry; break;
    case 270: *lx = LW - 1 - ry; *ly = rx; break;
    default: *lx = rx; *ly = ry; break;
    }
}

static inline void rotate(int lx, int ly, int *rx, int *ry)
{
    switch (s_rot) {
    case 90: *rx = LH - 1 - ly; *ry = lx; break;
    case 180: *rx = LW - 1 - lx; *ry = LH - 1 - ly; break;
    case 270: *rx = ly; *ry = LW - 1 - lx; break;
    default: *rx = lx; *ry = ly; break;
    }
}

static void fbdev_present(int x1, int y1, int x2, int y2)
{
    const uint16_t *fb = board_fb();
    int bytes = s_bpp / 8;
    if (s_identity) {
        for (int y = y1; y <= y2; y++) {
            uint8_t *dst = s_mem + (size_t)(y + s_oy) * s_stride + (size_t)(x1 + s_ox) * bytes;
            const uint16_t *src = fb + (size_t)y * LW + x1;
            if (bytes == 2 && s_var.red.offset == 11 && s_on) {
                memcpy(dst, src, (size_t)(x2 - x1 + 1) * 2);
            } else {
                for (int x = x1; x <= x2; x++, dst += bytes) put(dst, *src++);
            }
        }
        return;
    }
    // The area's corners, rotated, then scaled onto the panel.
    int ax, ay, bx, by;
    rotate(x1, y1, &ax, &ay);
    rotate(x2, y2, &bx, &by);
    int rx1 = ax < bx ? ax : bx, rx2 = ax < bx ? bx : ax;
    int ry1 = ay < by ? ay : by, ry2 = ay < by ? by : ay;
    int px1 = (int)floorf(rx1 * s_sx), px2 = (int)ceilf((rx2 + 1) * s_sx) - 1;
    int py1 = (int)floorf(ry1 * s_sy), py2 = (int)ceilf((ry2 + 1) * s_sy) - 1;
    if (px1 > 0) px1--;   // a blended column also takes from its left neighbour
    if (px2 >= s_dw) px2 = s_dw - 1;
    if (py2 >= s_dh) py2 = s_dh - 1;
    for (int py = py1; py <= py2; py++) {
        uint8_t *dst = s_mem + (size_t)(py + s_oy) * s_stride + (size_t)(px1 + s_ox) * bytes;
        int ry = s_row_r[py];
        for (int px = px1; px <= px2; px++, dst += bytes) {
            int lx, ly;
            unrotate(s_col_r[px], ry, &lx, &ly);
            uint16_t c = fb[(size_t)ly * LW + lx];
            unsigned w = s_col_w[px];
            if (w) {
                unrotate(s_col_r[px] + 1, ry, &lx, &ly);
                c = blend565(c, fb[(size_t)ly * LW + lx], w);
            }
            put(dst, c);
        }
    }
}

bool fbdev_map_touch(float fx, float fy, int *x, int *y)
{
    if (!s_mem) return false;
    float px = fx * s_pw - s_ox, py = fy * s_ph - s_oy;
    int rx = (int)(px / s_sx), ry = (int)(py / s_sy);
    if (rx < 0) rx = 0;
    if (ry < 0) ry = 0;
    if (rx >= s_rw) rx = s_rw - 1;
    if (ry >= s_rh) ry = s_rh - 1;
    unrotate(rx, ry, x, y);
    return true;
}

static void fbdev_backlight(bool on)
{
    if (backlight_sysfs_init()) {
        backlight_sysfs_set(on);
        return;
    }
    // No backlight control: blank the panel, or failing that paint it black.
    int fd = open(hub_cfg()->fbdev, O_RDWR | O_CLOEXEC);
    bool blanked = fd >= 0 && ioctl(fd, FBIOBLANK, on ? FB_BLANK_UNBLANK : FB_BLANK_POWERDOWN) == 0;
    if (fd >= 0) close(fd);
    if (!blanked) {
        s_on = on;
        fbdev_present(0, 0, LW - 1, LH - 1);
    }
}

static bool fbdev_init(void)
{
    const char *dev = hub_cfg()->fbdev;
    int fd = open(dev, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        ESP_LOGE(TAG, "can't open %s: %s", dev, strerror(errno));
        return false;
    }
    struct fb_fix_screeninfo fix;
    if (ioctl(fd, FBIOGET_VSCREENINFO, &s_var) != 0 || ioctl(fd, FBIOGET_FSCREENINFO, &fix) != 0) {
        ESP_LOGE(TAG, "%s: not a framebuffer", dev);
        close(fd);
        return false;
    }
    s_pw = (int)s_var.xres;
    s_ph = (int)s_var.yres;
    s_bpp = (int)s_var.bits_per_pixel;
    s_stride = (int)fix.line_length;
    if (s_bpp != 16 && s_bpp != 24 && s_bpp != 32) {
        ESP_LOGE(TAG, "%d bits per pixel is not supported", s_bpp);
        close(fd);
        return false;
    }
    s_mem_len = (size_t)fix.smem_len;
    s_mem = mmap(NULL, s_mem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (s_mem == MAP_FAILED) {
        s_mem = NULL;
        ESP_LOGE(TAG, "mmap: %s", strerror(errno));
        return false;
    }
    // Draw on the page that is showing.
    s_mem += (size_t)s_var.yoffset * s_stride + (size_t)s_var.xoffset * (s_bpp / 8);

    s_rot = hub_cfg()->rotate;
    s_rw = (s_rot == 90 || s_rot == 270) ? LH : LW;
    s_rh = (s_rot == 90 || s_rot == 270) ? LW : LH;
    // A panel pixel's width / height. The Raspberry Pi 7" display's are about 7% wider
    // than tall (154 x 86 mm for 800 x 480), which squashes circles; the frame is then
    // narrowed to match, with thin black bars at the sides.
    float aspect = hub_cfg()->pixel_aspect;
    if (aspect <= 0.0f) {
        aspect = 1.0f;
        if ((int)s_var.width > 0 && (int)s_var.height > 0) {
            float a = ((float)s_var.width / s_pw) / ((float)s_var.height / s_ph);
            if (a > 0.85f && a < 1.2f) aspect = a;   // anything else is a made-up size
        }
    }
    if (aspect > 0.98f && aspect < 1.02f) aspect = 1.0f;
    // Fit the frame, in physical units, inside the panel.
    float sy = (float)s_ph / s_rh, sx = (float)s_pw * aspect / s_rw;
    float s = sx < sy ? sx : sy;
    if (s >= 1.0f && s < 1.05f) s = 1.0f;   // a few spare pixels: just centre it
    s_sy = s;
    s_sx = s / aspect;
    s_dw = (int)(s_rw * s_sx + 0.5f);
    s_dh = (int)(s_rh * s_sy + 0.5f);
    if (s_dw > s_pw) s_dw = s_pw;
    if (s_dh > s_ph) s_dh = s_ph;
    s_ox = (s_pw - s_dw) / 2;
    s_oy = (s_ph - s_dh) / 2;
    s_identity = s_rot == 0 && s_dw == s_rw && s_dh == s_rh;
    s_col_r = malloc(sizeof(int) * (size_t)s_dw);
    s_col_w = malloc((size_t)s_dw);
    s_row_r = malloc(sizeof(int) * (size_t)s_dh);
    for (int i = 0; i < s_dw; i++) {
        // Panel column i's centre, in frame columns; blend the two it falls between.
        float f = (i + 0.5f) * s_rw / s_dw - 0.5f;
        if (f < 0) f = 0;
        int c = (int)f;
        if (c >= s_rw - 1) { s_col_r[i] = s_rw - 1; s_col_w[i] = 0; continue; }
        s_col_r[i] = c;
        s_col_w[i] = (uint8_t)((f - c) * 255.0f + 0.5f);
    }
    for (int i = 0; i < s_dh; i++) {
        int r = (int)((i + 0.5f) * s_rh / s_dh);
        s_row_r[i] = r < s_rh ? r : s_rh - 1;
    }
    ESP_LOGI(TAG, "%s: %dx%d, %d bpp; frame rotated %d, pixel aspect %.3f, shown %dx%d at %d,%d", dev, s_pw,
             s_ph, s_bpp, s_rot, aspect, s_dw, s_dh, s_ox, s_oy);

    claim_tty();
    // Clear the whole panel (the borders around a frame that doesn't fill it).
    for (int y = 0; y < s_ph; y++) memset(s_mem + (size_t)y * s_stride, 0, (size_t)s_pw * (s_bpp / 8));
    if (backlight_sysfs_init()) backlight_sysfs_set(true);
    touch_evdev_start();
    return true;
}

static void fbdev_run(void)
{
    while (!hub_quitting()) vTaskDelay(200);
}

const hub_backend_t hub_backend_fbdev = {
    .name = "fbdev",
    .init = fbdev_init,
    .present = fbdev_present,
    .backlight = fbdev_backlight,
    .run = fbdev_run,
};

#endif  // __linux__
