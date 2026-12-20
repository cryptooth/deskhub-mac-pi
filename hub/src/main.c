// Desk Hub on a Raspberry Pi or a Mac: the ESP32 firmware's screens and companion
// protocol (firmware/main), on Linux framebuffer + touch or in a desktop window.
//
//   deskhub-hub [--config FILE] [--backend fbdev|sdl|headless] [--port N] [--set key=value ...]
#include <limits.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "board.h"
#include "display.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "host.h"
#include "hub_server.h"
#include "net.h"
#include "nvs_flash.h"
#include "nvs.h"
#include "ota.h"
#include "ui.h"
#include "weather.h"

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

static const char *TAG = "main";
static atomic_int s_quit = -1;

void hub_request_quit(int code)
{
    int none = -1;
    atomic_compare_exchange_strong(&s_quit, &none, code);
}

bool hub_quitting(void)
{
    return atomic_load(&s_quit) >= 0;
}

int hub_quit_code(void)
{
    return atomic_load(&s_quit);
}

static void on_signal(int sig)
{
    (void)sig;
    hub_request_quit(0);
}

static void usage(void)
{
    fprintf(stderr,
            "usage: deskhub-hub [--config FILE] [--backend fbdev|sdl|headless] [--port N] [--set key=value]...\n"
            "Settings come from --config, $DESKHUB_CONFIG, /etc/deskhub/hub.conf or ~/.config/deskhub/hub.conf.\n");
}

static const hub_backend_t *pick_backend(const char *name)
{
#ifdef __linux__
    if (!strcmp(name, "fbdev")) return &hub_backend_fbdev;
#endif
#ifdef HUB_HAVE_SDL
    if (!strcmp(name, "sdl")) return &hub_backend_sdl;
#endif
    if (!strcmp(name, "headless")) return &hub_backend_headless;
    return NULL;
}

static void self_path(char *buf, size_t n, const char *argv0)
{
#ifdef __APPLE__
    uint32_t size = (uint32_t)n;
    if (_NSGetExecutablePath(buf, &size) == 0) return;
#elif defined(__linux__)
    ssize_t len = readlink("/proc/self/exe", buf, n - 1);
    if (len > 0) {
        buf[len] = 0;
        return;
    }
#endif
    strlcpy(buf, argv0, n);
}

int main(int argc, char **argv)
{
    esp_timer_get_time();   // starts the clock
    const char *config = NULL, *backend = NULL;
    int port = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--config") && i + 1 < argc) config = argv[++i];
        else if (!strcmp(argv[i], "--backend") && i + 1 < argc) backend = argv[++i];
        else if (!strcmp(argv[i], "--port") && i + 1 < argc) port = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--set") && i + 1 < argc) i++;   // after the file, below
        else {
            usage();
            return strcmp(argv[i], "--help") && strcmp(argv[i], "-h") ? 2 : 0;
        }
    }
    hub_cfg_load(config);
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--set") && i + 1 < argc) {
            char kv[512];
            strlcpy(kv, argv[++i], sizeof(kv));
            char *eq = strchr(kv, '=');
            if (!eq || (*eq = 0, !hub_cfg_set(kv, eq + 1))) {
                fprintf(stderr, "bad --set %s\n", argv[i]);
                return 2;
            }
        } else if (argv[i][0] == '-' && strcmp(argv[i], "--set")) {
            i++;
        }
    }
    hub_config_t *cfg = hub_cfg_mut();
    if (backend) strlcpy(cfg->backend, backend, sizeof(cfg->backend));
    if (port > 0) cfg->port = port;

    const hub_backend_t *b = pick_backend(cfg->backend);
    if (!b) {
        ESP_LOGE(TAG, "screen backend \"%s\" is not in this build", cfg->backend);
        return 2;
    }
    if (!strcmp(cfg->token, "change-me")) ESP_LOGW(TAG, "token is still \"change-me\"; set one in hub.conf");

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    ESP_ERROR_CHECK(nvs_flash_init());
    // The Display page's rotation (0 or 180), kept in NVS, wins over hub.conf.
    nvs_handle_t nh;
    if (nvs_open("hub", NVS_READONLY, &nh) == ESP_OK) {
        uint16_t rot;
        if (nvs_get_u16(nh, "rotate", &rot) == ESP_OK && rot % 90 == 0 && rot < 360) cfg->rotate = rot;
        nvs_close(nh);
    }
    board_set_backend(b);
    if (board_init() != ESP_OK) return 1;
    net_start();
    ESP_ERROR_CHECK(display_start());

    display_lock();
    ui_init();
    display_unlock();

    hub_server_start();
    ota_mark_valid();
    weather_start();
    ESP_LOGI(TAG, "Desk Hub on port %d (token from %s)", cfg->port, config ? config : "hub.conf");

    b->run();   // the screen's loop, on the main thread (SDL needs it there)

    int code = hub_quit_code();
    if (code == 3) {
        // esp_restart(): start over (the page layout changed).
        ESP_LOGI(TAG, "restarting");
        char self[PATH_MAX];
        self_path(self, sizeof(self), argv[0]);
        execv(self, argv);
        ESP_LOGE(TAG, "restart failed; exiting so the service starts it again");
        return 3;
    }
    return code < 0 ? 0 : code;
}
