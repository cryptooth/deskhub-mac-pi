// Sound tuning for an AirPlay speaker on the Pi: Shairport Sync playing through a
// DAC hat (see hub/scripts/setup-sound.sh). The Display page's sound panel sets bass,
// treble, loudness and a high-pass for small speakers; they change while music plays,
// with no restart, through Shairport Sync's D-Bus interface:
//
//   - bass, treble and the high-pass become one impulse response (a short WAV in the
//     state folder) that Shairport Sync convolves the music with;
//   - loudness is its own switch there.
//
// Shairport Sync forgets these when it restarts, so a worker thread checks every
// 20 s and sets them again. Nothing here needs root: the D-Bus policy that comes with
// Shairport Sync lets any user set its properties.
#include "board.h"

#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#ifdef __linux__
#include <fcntl.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#endif

#include "esp_log.h"
#include "host.h"

#define FS 44100
#define IR_LEN 4096
#define BASS_HZ 250.0
#define TREBLE_HZ 2500.0
#define HIGHPASS_HZ 90.0    // a small amp board needs its battery fitted for this much bass

#ifdef __linux__
static const char *TAG = "sound";
extern char **environ;

static const char *BUS_DEST = "org.gnome.ShairportSync";
static const char *BUS_PATH = "/org/gnome/ShairportSync";
static const char *BUS_IFACE = "org.gnome.ShairportSync";

static pthread_mutex_t s_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t s_cond = PTHREAD_COND_INITIALIZER;
static bool s_started, s_dirty;
static int s_bass, s_treble;
static bool s_loud = true, s_small = true;
static char s_ir[512];       // the file Shairport Sync was last given
static int s_ir_flip;

// ---- filters (RBJ audio EQ cookbook biquads) ----------------------------------

typedef struct {
    double b0, b1, b2, a1, a2;
} biquad_t;

static biquad_t shelf(bool high, double f0, double gain_db)
{
    double A = pow(10.0, gain_db / 40.0), w0 = 2 * M_PI * f0 / FS;
    double c = cos(w0), alpha = sin(w0) / 2 * sqrt(2.0);   // shelf slope 1
    double sa = 2 * sqrt(A) * alpha;
    double b0, b1, b2, a0, a1, a2;
    if (!high) {
        b0 = A * ((A + 1) - (A - 1) * c + sa);
        b1 = 2 * A * ((A - 1) - (A + 1) * c);
        b2 = A * ((A + 1) - (A - 1) * c - sa);
        a0 = (A + 1) + (A - 1) * c + sa;
        a1 = -2 * ((A - 1) + (A + 1) * c);
        a2 = (A + 1) + (A - 1) * c - sa;
    } else {
        b0 = A * ((A + 1) + (A - 1) * c + sa);
        b1 = -2 * A * ((A - 1) + (A + 1) * c);
        b2 = A * ((A + 1) + (A - 1) * c - sa);
        a0 = (A + 1) - (A - 1) * c + sa;
        a1 = 2 * ((A - 1) - (A + 1) * c);
        a2 = (A + 1) - (A - 1) * c - sa;
    }
    return (biquad_t){b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0};
}

static biquad_t highpass(double f0)
{
    double w0 = 2 * M_PI * f0 / FS, c = cos(w0), alpha = sin(w0) / (2 * M_SQRT1_2);
    double a0 = 1 + alpha;
    return (biquad_t){(1 + c) / 2 / a0, -(1 + c) / a0, (1 + c) / 2 / a0, -2 * c / a0, (1 - alpha) / a0};
}

static double magnitude(const biquad_t *f, int n, double hz)
{
    double w = 2 * M_PI * hz / FS, m = 1;
    for (int i = 0; i < n; i++) {
        // |B(e^jw)| / |A(e^jw)|
        double cr = cos(w), ci = -sin(w), c2r = cos(2 * w), c2i = -sin(2 * w);
        double br = f[i].b0 + f[i].b1 * cr + f[i].b2 * c2r, bi = f[i].b1 * ci + f[i].b2 * c2i;
        double ar = 1 + f[i].a1 * cr + f[i].a2 * c2r, ai = f[i].a1 * ci + f[i].a2 * c2i;
        m *= sqrt((br * br + bi * bi) / (ar * ar + ai * ai));
    }
    return m;
}

// The impulse response of the chain, scaled so that no frequency is boosted past
// -1 dB (a bass boost turns the rest down instead of clipping).
static void impulse(float *out, int bass, int treble, bool small)
{
    biquad_t f[3];
    int n = 0;
    if (small) f[n++] = highpass(HIGHPASS_HZ);
    if (bass) f[n++] = shelf(false, BASS_HZ, bass);
    if (treble) f[n++] = shelf(true, TREBLE_HZ, treble);

    double peak = 0;
    for (double hz = 20; hz < 20000; hz *= 1.02) {
        double m = magnitude(f, n, hz);
        if (m > peak) peak = m;
    }
    double scale = peak > 0.891 ? 0.891 / peak : 1.0;

    double s1[3] = {0}, s2[3] = {0};   // transposed direct form II state per stage
    for (int k = 0; k < IR_LEN; k++) {
        double x = k == 0 ? scale : 0;
        for (int i = 0; i < n; i++) {
            double y = f[i].b0 * x + s1[i];
            s1[i] = f[i].b1 * x - f[i].a1 * y + s2[i];
            s2[i] = f[i].b2 * x - f[i].a2 * y;
            x = y;
        }
        out[k] = (float)x;
    }
}

static void put32(FILE *f, uint32_t v)
{
    uint8_t b[4] = {v, v >> 8, v >> 16, v >> 24};
    fwrite(b, 1, 4, f);
}

static void put16(FILE *f, uint16_t v)
{
    uint8_t b[2] = {v, v >> 8};
    fwrite(b, 1, 2, f);
}

// A mono 32-bit float WAV.
static bool write_wav(const char *path, const float *x, int n)
{
    char tmp[600];
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return false;
    uint32_t data = (uint32_t)n * 4;
    fwrite("RIFF", 1, 4, f);
    put32(f, 4 + 26 + 12 + 8 + data);
    fwrite("WAVEfmt ", 1, 8, f);
    put32(f, 18);
    put16(f, 3);        // IEEE float
    put16(f, 1);        // mono
    put32(f, FS);
    put32(f, FS * 4);
    put16(f, 4);
    put16(f, 32);
    put16(f, 0);
    fwrite("fact", 1, 4, f);
    put32(f, 4);
    put32(f, (uint32_t)n);
    fwrite("data", 1, 4, f);
    put32(f, data);
    for (int i = 0; i < n; i++) {
        uint32_t v;
        memcpy(&v, &x[i], 4);
        put32(f, v);
    }
    bool ok = fclose(f) == 0;
    chmod(tmp, 0644);   // Shairport Sync runs as its own user
    return ok && rename(tmp, path) == 0;
}

// ---- D-Bus, through busctl ----------------------------------------------------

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
        while (rc == 0 && got + 1 < n && (r = read(fds[0], out + got, n - 1 - got)) > 0) got += (size_t)r;
        out[got] = 0;
        close(fds[0]);
    }
    if (rc != 0) return -1;
    int st;
    if (waitpid(pid, &st, 0) < 0) return -1;
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

static bool set_prop(const char *name, const char *sig, const char *value)
{
    char *argv[] = {"/usr/bin/busctl", "--system", "set-property", (char *)BUS_DEST, (char *)BUS_PATH,
                    (char *)BUS_IFACE, (char *)name, (char *)sig, (char *)value, NULL};
    return run(argv, NULL, 0) == 0;
}

// The impulse response file Shairport Sync uses now ("" when it is not running).
static void get_ir(char *out, size_t n)
{
    char buf[700];
    char *argv[] = {"/usr/bin/busctl", "--system", "get-property", (char *)BUS_DEST, (char *)BUS_PATH,
                    (char *)BUS_IFACE, "ConvolutionImpulseResponseFile", NULL};
    out[0] = 0;
    if (run(argv, buf, sizeof(buf)) != 0) return;
    char *a = strchr(buf, '"'), *b = a ? strrchr(buf, '"') : NULL;   // s "/path"
    if (a && b > a) {
        *b = 0;
        strlcpy(out, a + 1, n);
    }
}

static bool apply(int bass, int treble, bool loud, bool small)
{
    static float ir[IR_LEN];
    char dir[400], path[512];
    snprintf(dir, sizeof(dir), "%s/sound", hub_cfg()->state_dir);
    mkdir(dir, 0755);
    chmod(dir, 0755);
    // A new name each time, so Shairport Sync reads the file again.
    snprintf(path, sizeof(path), "%s/eq-%c.wav", dir, s_ir_flip ? 'b' : 'a');
    s_ir_flip = !s_ir_flip;
    impulse(ir, bass, treble, small);
    if (!write_wav(path, ir, IR_LEN)) {
        ESP_LOGW(TAG, "can't write %s", path);
        return false;
    }
    bool ok = set_prop("ConvolutionImpulseResponseFile", "s", path) &&
              set_prop("ConvolutionGain", "d", "0") && set_prop("Convolution", "b", "true") &&
              set_prop("Loudness", "b", loud ? "true" : "false");
    if (ok) {
        strlcpy(s_ir, path, sizeof(s_ir));
        ESP_LOGI(TAG, "bass %+d dB, treble %+d dB, loudness %s, high-pass %s", bass, treble, loud ? "on" : "off",
                 small ? "on" : "off");
    }
    return ok;
}

static void *worker(void *arg)
{
    (void)arg;
    pthread_mutex_lock(&s_lock);
    for (;;) {
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += 20;
        while (!s_dirty && pthread_cond_timedwait(&s_cond, &s_lock, &until) == 0) {
        }
        if (s_dirty) {
            // Let a moving slider settle a little.
            pthread_mutex_unlock(&s_lock);
            usleep(250 * 1000);
            pthread_mutex_lock(&s_lock);
        }
        bool dirty = s_dirty;
        s_dirty = false;
        int bass = s_bass, treble = s_treble;
        bool loud = s_loud, small = s_small;
        pthread_mutex_unlock(&s_lock);

        bool again = dirty;
        if (!again) {
            // Shairport Sync restarted (or started late): set everything again.
            char now[512];
            get_ir(now, sizeof(now));
            again = now[0] && strcmp(now, s_ir) != 0;
        }
        if (again && !apply(bass, treble, loud, small)) s_ir[0] = 0;
        pthread_mutex_lock(&s_lock);
    }
    return NULL;
}

bool board_has_sound(void)
{
    return access("/usr/bin/busctl", X_OK) == 0 && access("/etc/shairport-sync.conf", R_OK) == 0;
}

void board_sound_set(int bass_db, int treble_db, bool loudness, bool small_speakers)
{
    if (!board_has_sound()) return;
    pthread_mutex_lock(&s_lock);
    s_bass = bass_db < -12 ? -12 : bass_db > 12 ? 12 : bass_db;
    s_treble = treble_db < -12 ? -12 : treble_db > 12 ? 12 : treble_db;
    s_loud = loudness;
    s_small = small_speakers;
    s_dirty = true;
    if (!s_started) {
        pthread_t t;
        s_started = pthread_create(&t, NULL, worker, NULL) == 0;
        if (s_started) pthread_detach(t);
    }
    pthread_cond_signal(&s_cond);
    pthread_mutex_unlock(&s_lock);
}

#else   // macOS: no sound hat

bool board_has_sound(void)
{
    return false;
}

void board_sound_set(int bass_db, int treble_db, bool loudness, bool small_speakers)
{
    (void)bass_db;
    (void)treble_db;
    (void)loudness;
    (void)small_speakers;
}
#endif
