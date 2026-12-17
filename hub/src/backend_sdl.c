// A window on the desktop (macOS, or Linux with a desktop): the hub for trying
// things out next to the companion. The mouse is the touch screen.
#ifdef HUB_HAVE_SDL

#include <SDL.h>
#include <stdatomic.h>

#include "board.h"
#include "esp_log.h"
#include "host.h"

static const char *TAG = "sdl";

static SDL_Window *s_win;
static SDL_Renderer *s_ren;
static SDL_Texture *s_tex;
static atomic_bool s_dirty;
static atomic_bool s_on = true;

static bool sdl_init(void)
{
    SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "linear");
    if (SDL_Init(SDL_INIT_VIDEO) != 0) {
        ESP_LOGE(TAG, "SDL_Init: %s", SDL_GetError());
        return false;
    }
    int s = hub_cfg()->window_scale;
    s_win = SDL_CreateWindow("Desk Hub", SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED, BOARD_WIDTH * s,
                             BOARD_HEIGHT * s, SDL_WINDOW_ALLOW_HIGHDPI | SDL_WINDOW_RESIZABLE);
    if (!s_win) {
        ESP_LOGE(TAG, "window: %s", SDL_GetError());
        return false;
    }
    s_ren = SDL_CreateRenderer(s_win, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
    if (!s_ren) s_ren = SDL_CreateRenderer(s_win, -1, 0);
    if (!s_ren) {
        ESP_LOGE(TAG, "renderer: %s", SDL_GetError());
        return false;
    }
    SDL_RenderSetLogicalSize(s_ren, BOARD_WIDTH, BOARD_HEIGHT);
    s_tex = SDL_CreateTexture(s_ren, SDL_PIXELFORMAT_RGB565, SDL_TEXTUREACCESS_STREAMING, BOARD_WIDTH, BOARD_HEIGHT);
    return s_tex != NULL;
}

static void sdl_present(int x1, int y1, int x2, int y2)
{
    (void)x1, (void)y1, (void)x2, (void)y2;
    atomic_store(&s_dirty, true);
}

static void sdl_backlight(bool on)
{
    atomic_store(&s_on, on);
    atomic_store(&s_dirty, true);
}

static void sdl_run(void)
{
    bool down = false;
    while (!hub_quitting()) {
        SDL_Event e;
        if (SDL_WaitEventTimeout(&e, 15)) {
            do {
                switch (e.type) {
                case SDL_QUIT: hub_request_quit(0); break;
                case SDL_MOUSEBUTTONDOWN:
                    if (e.button.button == SDL_BUTTON_LEFT) {
                        down = true;
                        board_touch_set(true, e.button.x, e.button.y);
                    }
                    break;
                case SDL_MOUSEBUTTONUP:
                    if (e.button.button == SDL_BUTTON_LEFT) {
                        down = false;
                        board_touch_set(false, e.button.x, e.button.y);
                    }
                    break;
                case SDL_MOUSEMOTION:
                    if (down) board_touch_set(true, e.motion.x, e.motion.y);
                    break;
                case SDL_WINDOWEVENT: atomic_store(&s_dirty, true); break;
                default: break;
                }
            } while (SDL_PollEvent(&e));
        }
        if (atomic_exchange(&s_dirty, false)) {
            SDL_SetRenderDrawColor(s_ren, 0, 0, 0, 255);
            SDL_RenderClear(s_ren);
            if (atomic_load(&s_on)) {
                SDL_UpdateTexture(s_tex, NULL, board_fb(), BOARD_WIDTH * 2);
                SDL_RenderCopy(s_ren, s_tex, NULL, NULL);
            }
            SDL_RenderPresent(s_ren);
        }
    }
    SDL_DestroyWindow(s_win);
    SDL_Quit();
}

const hub_backend_t hub_backend_sdl = {
    .name = "sdl",
    .init = sdl_init,
    .present = sdl_present,
    .backlight = sdl_backlight,
    .run = sdl_run,
};

#endif  // HUB_HAVE_SDL
