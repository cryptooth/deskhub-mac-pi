// ESP-IDF / FreeRTOS calls the shared firmware sources make, on POSIX.
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "esp_err.h"
#include "esp_log.h"
#include "esp_random.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "host.h"

// ---- log ------------------------------------------------------------------

static int s_verbose = -1;

void hub_log(char level, const char *tag, const char *fmt, ...)
{
    if (s_verbose < 0) s_verbose = getenv("DESKHUB_DEBUG") != NULL;
    if (level == 'D' && !s_verbose) return;
    char ts[16];
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    strftime(ts, sizeof(ts), "%H:%M:%S", &tm);
    va_list ap;
    va_start(ap, fmt);
    flockfile(stderr);
    fprintf(stderr, "%c %s %s: ", level, ts, tag);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    funlockfile(stderr);
    va_end(ap);
}

const char *esp_err_to_name(esp_err_t err)
{
    switch (err) {
    case ESP_OK: return "ESP_OK";
    case ESP_FAIL: return "ESP_FAIL";
    case ESP_ERR_NO_MEM: return "ESP_ERR_NO_MEM";
    case ESP_ERR_INVALID_ARG: return "ESP_ERR_INVALID_ARG";
    case ESP_ERR_INVALID_STATE: return "ESP_ERR_INVALID_STATE";
    case ESP_ERR_INVALID_SIZE: return "ESP_ERR_INVALID_SIZE";
    case ESP_ERR_NOT_FOUND: return "ESP_ERR_NOT_FOUND";
    case ESP_ERR_NOT_SUPPORTED: return "ESP_ERR_NOT_SUPPORTED";
    case ESP_ERR_TIMEOUT: return "ESP_ERR_TIMEOUT";
    case ESP_ERR_NVS_NOT_FOUND: return "ESP_ERR_NVS_NOT_FOUND";
    default: return "error";
    }
}

// ---- time and randomness ----------------------------------------------------

int64_t esp_timer_get_time(void)
{
    static struct timespec t0;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (!t0.tv_sec && !t0.tv_nsec) t0 = now;   // first call: the hub's start
    return (int64_t)(now.tv_sec - t0.tv_sec) * 1000000 + (now.tv_nsec - t0.tv_nsec) / 1000;
}

uint32_t esp_random(void)
{
#ifdef __APPLE__
    return arc4random();
#else
    static int fd = -1;
    uint32_t v;
    if (fd < 0) fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0 && read(fd, &v, sizeof(v)) == sizeof(v)) return v;
    return (uint32_t)rand();
#endif
}

// ---- tasks and mutexes --------------------------------------------------------

typedef struct {
    TaskFunction_t fn;
    void *arg;
} task_start_t;

static void *task_main(void *p)
{
    task_start_t st = *(task_start_t *)p;
    free(p);
    st.fn(st.arg);
    return NULL;
}

BaseType_t xTaskCreate(TaskFunction_t fn, const char *name, uint32_t stack, void *arg, UBaseType_t prio,
                       TaskHandle_t *out)
{
    (void)name;
    (void)prio;
    task_start_t *st = malloc(sizeof(*st));
    if (!st) return pdFAIL;
    st->fn = fn;
    st->arg = arg;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    // ESP stacks are sized in bytes for a 32-bit chip; give 64-bit code room.
    size_t sz = (size_t)stack * 4;
    if (sz < 256 * 1024) sz = 256 * 1024;
    pthread_attr_setstacksize(&attr, sz);
    pthread_t th;
    int rc = pthread_create(&th, &attr, task_main, st);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        free(st);
        return pdFAIL;
    }
    if (out) *out = NULL;
    return pdPASS;
}

BaseType_t xTaskCreatePinnedToCore(TaskFunction_t fn, const char *name, uint32_t stack, void *arg,
                                   UBaseType_t prio, TaskHandle_t *out, BaseType_t core)
{
    (void)core;
    return xTaskCreate(fn, name, stack, arg, prio, out);
}

void vTaskDelete(TaskHandle_t task)
{
    if (task == NULL) pthread_exit(NULL);
}

void vTaskDelay(TickType_t ticks)
{
    struct timespec ts = {.tv_sec = ticks / 1000, .tv_nsec = (long)(ticks % 1000) * 1000000L};
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
}

struct hub_mutex {
    pthread_mutex_t m;
};

SemaphoreHandle_t xSemaphoreCreateRecursiveMutex(void)
{
    SemaphoreHandle_t s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    pthread_mutexattr_t a;
    pthread_mutexattr_init(&a);
    pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&s->m, &a);
    pthread_mutexattr_destroy(&a);
    return s;
}

BaseType_t xSemaphoreTakeRecursive(SemaphoreHandle_t s, TickType_t wait)
{
    (void)wait;
    return pthread_mutex_lock(&s->m) == 0 ? pdTRUE : pdFALSE;
}

BaseType_t xSemaphoreGiveRecursive(SemaphoreHandle_t s)
{
    return pthread_mutex_unlock(&s->m) == 0 ? pdTRUE : pdFALSE;
}

// ---- restart ------------------------------------------------------------------

void esp_restart(void)
{
    // The main loop exits with code 3 and main() starts the program again.
    hub_request_quit(3);
    for (;;) pause();
}

// ---- strlcpy for C libraries without it ------------------------------------------

#if !defined(__APPLE__) && !defined(HUB_HAVE_STRLCPY)
size_t strlcpy(char *dst, const char *src, size_t size)
{
    size_t n = strlen(src);
    if (size) {
        size_t c = n < size - 1 ? n : size - 1;
        memcpy(dst, src, c);
        dst[c] = 0;
    }
    return n;
}

size_t strlcat(char *dst, const char *src, size_t size)
{
    size_t d = strnlen(dst, size);
    if (d == size) return size + strlen(src);
    return d + strlcpy(dst + d, src, size - d);
}
#endif
