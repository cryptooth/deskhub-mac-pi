// A small HTTP/1.1 + web socket server with ESP-IDF's esp_http_server API, so the
// firmware's hub_server.c runs unchanged. One thread does all the socket work:
// handlers, close callbacks and queued work all run on it, as on the ESP32.
#include "esp_http_server.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "esp_log.h"
#include "sha1.h"

static const char *TAG = "httpd";

#define MAX_CONNS 8
#define MAX_HANDLERS 24
#define MAX_HEADER 8192
#define MAX_WS_MESSAGE (1024 * 1024)
#define IO_TIMEOUT_S 5

typedef struct conn {
    int fd;
    bool ws;
    bool closing;
    uint64_t last_used;
    uint8_t *in;
    size_t in_len, in_cap;
    // the HTTP request being handled
    const httpd_uri_t *handler;
    size_t body_left;
    char query[512];
    bool resp_started;
    bool resp_chunked;
    char resp_type[64];
    char resp_status[48];
    // the web socket message being put together / handed to the handler
    uint8_t *msg;
    size_t msg_len;
    int msg_type;
} conn_t;

typedef struct work {
    httpd_work_fn_t fn;
    void *arg;
    struct work *next;
} work_t;

typedef struct server {
    httpd_config_t cfg;
    int listen_fd;
    int wake[2];
    httpd_uri_t handlers[MAX_HANDLERS];
    int handler_count;
    conn_t *conns[MAX_CONNS];
    pthread_mutex_t work_lock;
    work_t *work_head, *work_tail;
    uint64_t tick;
} server_t;

// ---- helpers ---------------------------------------------------------------

static bool write_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0
#ifdef MSG_NOSIGNAL
                         | MSG_NOSIGNAL
#endif
        );
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n;
        len -= (size_t)n;
    }
    return true;
}

static conn_t *conn_of(httpd_req_t *r)
{
    return (conn_t *)r->aux;
}

static conn_t *find_conn(server_t *s, int fd)
{
    for (int i = 0; i < MAX_CONNS; i++) {
        if (s->conns[i] && s->conns[i]->fd == fd) return s->conns[i];
    }
    return NULL;
}

static void close_conn(server_t *s, int slot)
{
    conn_t *c = s->conns[slot];
    if (!c) return;
    s->conns[slot] = NULL;
    if (s->cfg.close_fn) s->cfg.close_fn(s, c->fd);   // closes the socket itself
    else close(c->fd);
    free(c->in);
    free(c->msg);
    free(c);
}

static void consume(conn_t *c, size_t n)
{
    memmove(c->in, c->in + n, c->in_len - n);
    c->in_len -= n;
}

static void base64(const uint8_t *in, size_t len, char *out)
{
    static const char t[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t o = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = in[i] << 16 | (i + 1 < len ? in[i + 1] << 8 : 0) | (i + 2 < len ? in[i + 2] : 0);
        out[o++] = t[(v >> 18) & 63];
        out[o++] = t[(v >> 12) & 63];
        out[o++] = i + 1 < len ? t[(v >> 6) & 63] : '=';
        out[o++] = i + 2 < len ? t[v & 63] : '=';
    }
    out[o] = 0;
}

// The value of header `name` in the header block, or false.
static bool header(const char *hdrs, const char *name, char *out, size_t n)
{
    size_t nl = strlen(name);
    for (const char *p = hdrs; p && *p; p = strstr(p, "\r\n")) {
        if (p[0] == '\r') p += 2;
        if (!strncasecmp(p, name, nl) && p[nl] == ':') {
            p += nl + 1;
            while (*p == ' ' || *p == '\t') p++;
            const char *e = strstr(p, "\r\n");
            size_t len = e ? (size_t)(e - p) : strlen(p);
            if (len >= n) len = n - 1;
            memcpy(out, p, len);
            out[len] = 0;
            return true;
        }
    }
    return false;
}

// ---- responses -------------------------------------------------------------

static bool send_head(conn_t *c, const char *status, const char *type, long long content_len)
{
    char h[512];
    int n;
    if (content_len >= 0) {
        n = snprintf(h, sizeof(h),
                     "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %lld\r\nConnection: close\r\n\r\n",
                     status, type, content_len);
    } else {
        n = snprintf(h, sizeof(h),
                     "HTTP/1.1 %s\r\nContent-Type: %s\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
                     status, type);
    }
    c->resp_started = true;
    return write_all(c->fd, h, (size_t)n);
}

esp_err_t httpd_resp_set_type(httpd_req_t *r, const char *type)
{
    strlcpy(conn_of(r)->resp_type, type, sizeof(conn_of(r)->resp_type));
    return ESP_OK;
}

esp_err_t httpd_resp_set_status(httpd_req_t *r, const char *status)
{
    strlcpy(conn_of(r)->resp_status, status, sizeof(conn_of(r)->resp_status));
    return ESP_OK;
}

esp_err_t httpd_resp_send(httpd_req_t *r, const char *buf, ssize_t len)
{
    conn_t *c = conn_of(r);
    if (c->resp_started) return ESP_ERR_INVALID_STATE;
    if (len < 0) len = buf ? (ssize_t)strlen(buf) : 0;
    bool ok = send_head(c, c->resp_status, c->resp_type, len) && (len == 0 || write_all(c->fd, buf, (size_t)len));
    c->closing = true;
    return ok ? ESP_OK : ESP_FAIL;
}

esp_err_t httpd_resp_sendstr(httpd_req_t *r, const char *str)
{
    return httpd_resp_send(r, str, str ? (ssize_t)strlen(str) : 0);
}

esp_err_t httpd_resp_send_chunk(httpd_req_t *r, const char *buf, ssize_t len)
{
    conn_t *c = conn_of(r);
    if (!c->resp_started) {
        if (!send_head(c, c->resp_status, c->resp_type, -1)) return ESP_FAIL;
        c->resp_chunked = true;
    }
    if (len < 0) len = buf ? (ssize_t)strlen(buf) : 0;
    char hdr[24];
    int n = snprintf(hdr, sizeof(hdr), "%zx\r\n", (size_t)(buf ? len : 0));
    bool ok = write_all(c->fd, hdr, (size_t)n);
    if (ok && buf && len) ok = write_all(c->fd, buf, (size_t)len);
    if (ok) ok = write_all(c->fd, "\r\n", 2);
    if (!buf || !len) c->closing = true;   // the last chunk
    return ok ? ESP_OK : ESP_FAIL;
}

esp_err_t httpd_resp_send_err(httpd_req_t *r, httpd_err_code_t error, const char *msg)
{
    const char *status = error == 400 ? "400 Bad Request" : error == 403 ? "403 Forbidden"
                       : error == 404 ? "404 Not Found" : error == 408 ? "408 Request Timeout"
                       : error == 501 ? "501 Not Implemented" : "500 Internal Server Error";
    httpd_resp_set_status(r, status);
    httpd_resp_set_type(r, "text/plain");
    httpd_resp_sendstr(r, msg ? msg : status);
    return ESP_FAIL;
}

// ---- requests --------------------------------------------------------------

int httpd_req_recv(httpd_req_t *r, char *buf, size_t len)
{
    conn_t *c = conn_of(r);
    if (c->body_left == 0) return 0;
    if (len > c->body_left) len = c->body_left;
    if (c->in_len > 0) {
        size_t n = c->in_len < len ? c->in_len : len;
        memcpy(buf, c->in, n);
        consume(c, n);
        c->body_left -= n;
        return (int)n;
    }
    struct pollfd p = {.fd = c->fd, .events = POLLIN};
    int pr = poll(&p, 1, IO_TIMEOUT_S * 1000);
    if (pr == 0) return HTTPD_SOCK_ERR_TIMEOUT;
    ssize_t n = recv(c->fd, buf, len, 0);
    if (n <= 0) return HTTPD_SOCK_ERR_FAIL;
    c->body_left -= (size_t)n;
    return (int)n;
}

size_t httpd_req_get_url_query_len(httpd_req_t *r)
{
    return strlen(conn_of(r)->query);
}

esp_err_t httpd_req_get_url_query_str(httpd_req_t *r, char *buf, size_t len)
{
    conn_t *c = conn_of(r);
    if (!c->query[0]) return ESP_ERR_NOT_FOUND;
    strlcpy(buf, c->query, len);
    return ESP_OK;
}

esp_err_t httpd_query_key_value(const char *qry, const char *key, char *val, size_t val_size)
{
    size_t kl = strlen(key);
    for (const char *p = qry; p && *p; p = strchr(p, '&') ? strchr(p, '&') + 1 : NULL) {
        if (!strncmp(p, key, kl) && p[kl] == '=') {
            p += kl + 1;
            size_t n = strcspn(p, "&");
            if (n >= val_size) n = val_size - 1;
            memcpy(val, p, n);
            val[n] = 0;
            return ESP_OK;
        }
    }
    return ESP_ERR_NOT_FOUND;
}

int httpd_req_to_sockfd(httpd_req_t *r)
{
    return conn_of(r)->fd;
}

esp_err_t httpd_req_async_handler_begin(httpd_req_t *r, httpd_req_t **out)
{
    (void)r;
    (void)out;
    return ESP_ERR_NOT_SUPPORTED;
}

esp_err_t httpd_req_async_handler_complete(httpd_req_t *r)
{
    (void)r;
    return ESP_OK;
}

// ---- web sockets -----------------------------------------------------------

esp_err_t httpd_ws_recv_frame(httpd_req_t *r, httpd_ws_frame_t *frame, size_t max_len)
{
    conn_t *c = conn_of(r);
    if (!c->ws || !c->msg) return ESP_ERR_INVALID_STATE;
    frame->type = (httpd_ws_type_t)c->msg_type;
    frame->final = true;
    frame->fragmented = false;
    if (max_len == 0) {
        frame->len = c->msg_len;
        return ESP_OK;
    }
    size_t n = c->msg_len < max_len ? c->msg_len : max_len;
    memcpy(frame->payload, c->msg, n);
    frame->len = n;
    return ESP_OK;
}

static bool ws_write(int fd, int opcode, const uint8_t *data, size_t len)
{
    uint8_t h[10];
    size_t hl;
    h[0] = 0x80 | (opcode & 0x0f);
    if (len < 126) {
        h[1] = (uint8_t)len;
        hl = 2;
    } else if (len < 65536) {
        h[1] = 126;
        h[2] = len >> 8;
        h[3] = len & 0xff;
        hl = 4;
    } else {
        h[1] = 127;
        for (int i = 0; i < 8; i++) h[2 + i] = (uint8_t)((uint64_t)len >> (56 - 8 * i));
        hl = 10;
    }
    return write_all(fd, h, hl) && (len == 0 || write_all(fd, data, len));
}

esp_err_t httpd_ws_send_frame_async(httpd_handle_t hd, int fd, httpd_ws_frame_t *frame)
{
    server_t *s = hd;
    conn_t *c = find_conn(s, fd);
    if (!c || !c->ws) return ESP_ERR_INVALID_ARG;
    if (!ws_write(fd, frame->type, frame->payload, frame->len)) {
        c->closing = true;
        return ESP_FAIL;
    }
    return ESP_OK;
}

esp_err_t httpd_sess_trigger_close(httpd_handle_t hd, int sockfd)
{
    conn_t *c = find_conn(hd, sockfd);
    if (!c) return ESP_ERR_NOT_FOUND;
    c->closing = true;
    return ESP_OK;
}

esp_err_t httpd_queue_work(httpd_handle_t hd, httpd_work_fn_t fn, void *arg)
{
    server_t *s = hd;
    work_t *w = malloc(sizeof(*w));
    if (!w) return ESP_ERR_NO_MEM;
    w->fn = fn;
    w->arg = arg;
    w->next = NULL;
    pthread_mutex_lock(&s->work_lock);
    if (s->work_tail) s->work_tail->next = w;
    else s->work_head = w;
    s->work_tail = w;
    pthread_mutex_unlock(&s->work_lock);
    char b = 1;
    (void)!write(s->wake[1], &b, 1);
    return ESP_OK;
}

// Handles every complete frame in the buffer. False: close the connection.
static bool ws_process(server_t *s, conn_t *c)
{
    while (c->in_len >= 2) {
        uint8_t *p = c->in;
        bool fin = p[0] & 0x80;
        int op = p[0] & 0x0f;
        bool masked = p[1] & 0x80;
        uint64_t len = p[1] & 0x7f;
        size_t hl = 2;
        if (len == 126) {
            if (c->in_len < 4) return true;
            len = (uint64_t)p[2] << 8 | p[3];
            hl = 4;
        } else if (len == 127) {
            if (c->in_len < 10) return true;
            len = 0;
            for (int i = 0; i < 8; i++) len = len << 8 | p[2 + i];
            hl = 10;
        }
        if (len > MAX_WS_MESSAGE) return false;
        size_t mask_at = hl;
        if (masked) hl += 4;
        if (c->in_len < hl + len) return true;   // wait for the rest
        uint8_t *data = p + hl;
        if (masked) {
            for (uint64_t i = 0; i < len; i++) data[i] ^= p[mask_at + (i & 3)];
        }

        bool keep = true;
        if (op == HTTPD_WS_TYPE_PING) {
            keep = ws_write(c->fd, HTTPD_WS_TYPE_PONG, data, (size_t)len);
        } else if (op == HTTPD_WS_TYPE_CLOSE) {
            ws_write(c->fd, HTTPD_WS_TYPE_CLOSE, data, len >= 2 ? 2 : 0);
            keep = false;
        } else if (op == HTTPD_WS_TYPE_PONG) {
            // nothing
        } else if (op == HTTPD_WS_TYPE_TEXT || op == HTTPD_WS_TYPE_BINARY || op == HTTPD_WS_TYPE_CONTINUE) {
            if (op != HTTPD_WS_TYPE_CONTINUE) {
                c->msg_len = 0;
                c->msg_type = op;
            }
            if (c->msg_len + len > MAX_WS_MESSAGE) return false;
            uint8_t *m = realloc(c->msg, c->msg_len + len + 1);
            if (!m) return false;
            c->msg = m;
            memcpy(c->msg + c->msg_len, data, (size_t)len);
            c->msg_len += (size_t)len;
            if (fin) {
                httpd_req_t req = {.handle = s, .method = HTTP_WS_FRAME, .aux = c,
                                   .user_ctx = c->handler ? c->handler->user_ctx : NULL};
                if (c->handler) strlcpy(req.uri, c->handler->uri, sizeof(req.uri));
                esp_err_t err = c->handler ? c->handler->handler(&req) : ESP_FAIL;
                free(c->msg);
                c->msg = NULL;
                c->msg_len = 0;
                if (err != ESP_OK) keep = false;
            }
        } else {
            keep = false;
        }
        consume(c, hl + (size_t)len);
        if (!keep || c->closing) return false;
    }
    return true;
}

// ---- HTTP requests ---------------------------------------------------------

static const httpd_uri_t *route(server_t *s, const char *path, int method, bool *path_found)
{
    *path_found = false;
    for (int i = 0; i < s->handler_count; i++) {
        if (strcmp(s->handlers[i].uri, path) != 0) continue;
        *path_found = true;
        if (s->handlers[i].method == method) return &s->handlers[i];
    }
    return NULL;
}

// A complete header block is in the buffer. False: close the connection.
static bool http_process(server_t *s, conn_t *c)
{
    char *end = strstr((char *)c->in, "\r\n\r\n");
    if (!end) return c->in_len < MAX_HEADER;
    *end = 0;
    size_t head_len = (size_t)(end - (char *)c->in) + 4;
    char *hdrs = strstr((char *)c->in, "\r\n");
    char method_s[8] = "", target[600] = "";
    if (sscanf((char *)c->in, "%7s %599s", method_s, target) != 2) return false;
    int method = !strcmp(method_s, "GET") ? HTTP_GET : !strcmp(method_s, "POST") ? HTTP_POST
               : !strcmp(method_s, "PUT") ? HTTP_PUT : !strcmp(method_s, "HEAD") ? HTTP_HEAD
               : !strcmp(method_s, "DELETE") ? HTTP_DELETE : -1;
    char *q = strchr(target, '?');
    c->query[0] = 0;
    if (q) {
        *q = 0;
        strlcpy(c->query, q + 1, sizeof(c->query));
    }
    char v[128];
    c->body_left = header(hdrs, "Content-Length", v, sizeof(v)) ? (size_t)strtoull(v, NULL, 10) : 0;
    bool upgrade = header(hdrs, "Upgrade", v, sizeof(v)) && !strcasecmp(v, "websocket");
    char key[80] = "";
    header(hdrs, "Sec-WebSocket-Key", key, sizeof(key));

    httpd_req_t req = {.handle = s, .method = method, .aux = c, .content_len = c->body_left};
    strlcpy(req.uri, target, sizeof(req.uri));
    if (c->query[0]) {
        strlcat(req.uri, "?", sizeof(req.uri));
        strlcat(req.uri, c->query, sizeof(req.uri));
    }
    strlcpy(c->resp_type, "text/html", sizeof(c->resp_type));
    strlcpy(c->resp_status, "200 OK", sizeof(c->resp_status));
    c->resp_started = false;
    consume(c, head_len);

    bool found;
    const httpd_uri_t *h = route(s, target, method, &found);
    if (!h) {
        httpd_resp_send_err(&req, found ? 501 : 404, found ? "method not allowed" : "not found");
        return false;
    }
    req.user_ctx = h->user_ctx;
    if (h->is_websocket) {
        if (!upgrade || !key[0]) {
            httpd_resp_send_err(&req, 400, "web socket only");
            return false;
        }
        char cat[128];
        uint8_t digest[20];
        char accept[32];
        snprintf(cat, sizeof(cat), "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", key);
        sha1((const uint8_t *)cat, strlen(cat), digest);
        base64(digest, 20, accept);
        char resp[256];
        int n = snprintf(resp, sizeof(resp),
                         "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                         "Sec-WebSocket-Accept: %s\r\n\r\n",
                         accept);
        if (!write_all(c->fd, resp, (size_t)n)) return false;
        c->ws = true;
        c->handler = h;
        if (h->handler(&req) != ESP_OK) return false;
        return ws_process(s, c);   // frames that came with the handshake
    }
    c->handler = h;
    esp_err_t err = h->handler(&req);
    if (c->resp_started && c->resp_chunked && !c->closing) httpd_resp_send_chunk(&req, NULL, 0);
    if (!c->resp_started && err == ESP_OK) httpd_resp_sendstr(&req, "");
    (void)err;
    return false;   // Connection: close after every plain request
}

// ---- the server loop ---------------------------------------------------------

static void accept_one(server_t *s)
{
    int fd = accept(s->listen_fd, NULL, NULL);
    if (fd < 0) return;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    struct timeval tv = {.tv_sec = IO_TIMEOUT_S};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int slot = -1;
    for (int i = 0; i < MAX_CONNS; i++) {
        if (!s->conns[i]) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        // Full: drop the connection that has been quiet longest (LRU purge).
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < MAX_CONNS; i++) {
            if (s->conns[i]->last_used < oldest) {
                oldest = s->conns[i]->last_used;
                slot = i;
            }
        }
        close_conn(s, slot);
    }
    conn_t *c = calloc(1, sizeof(*c));
    c->fd = fd;
    c->last_used = ++s->tick;
    c->in_cap = 16384;
    c->in = malloc(c->in_cap + 1);
    s->conns[slot] = c;
}

static bool read_conn(server_t *s, conn_t *c)
{
    if (c->in_cap - c->in_len < 4096) {
        size_t cap = c->in_cap * 2;
        if (cap > MAX_WS_MESSAGE + 64 * 1024) cap = MAX_WS_MESSAGE + 64 * 1024;
        if (cap <= c->in_cap) return false;
        uint8_t *p = realloc(c->in, cap + 1);
        if (!p) return false;
        c->in = p;
        c->in_cap = cap;
    }
    ssize_t n = recv(c->fd, c->in + c->in_len, c->in_cap - c->in_len, 0);
    if (n < 0 && (errno == EINTR || errno == EAGAIN)) return true;
    if (n <= 0) return false;
    c->in_len += (size_t)n;
    c->in[c->in_len] = 0;
    c->last_used = ++s->tick;
    return c->ws ? ws_process(s, c) : http_process(s, c);
}

static void run_work(server_t *s)
{
    char buf[64];
    while (read(s->wake[0], buf, sizeof(buf)) > 0) {
    }
    for (;;) {
        pthread_mutex_lock(&s->work_lock);
        work_t *w = s->work_head;
        if (w) {
            s->work_head = w->next;
            if (!s->work_head) s->work_tail = NULL;
        }
        pthread_mutex_unlock(&s->work_lock);
        if (!w) break;
        w->fn(w->arg);
        free(w);
    }
}

static void *server_main(void *arg)
{
    server_t *s = arg;
    struct pollfd fds[MAX_CONNS + 2];
    int slot_of[MAX_CONNS + 2];
    for (;;) {
        int n = 0;
        fds[n++] = (struct pollfd){.fd = s->listen_fd, .events = POLLIN};
        fds[n++] = (struct pollfd){.fd = s->wake[0], .events = POLLIN};
        for (int i = 0; i < MAX_CONNS; i++) {
            if (!s->conns[i]) continue;
            slot_of[n] = i;
            fds[n++] = (struct pollfd){.fd = s->conns[i]->fd, .events = POLLIN};
        }
        if (poll(fds, (nfds_t)n, 1000) < 0) {
            if (errno == EINTR) continue;
            ESP_LOGE(TAG, "poll: %s", strerror(errno));
            usleep(100000);
            continue;
        }
        if (fds[1].revents) run_work(s);
        for (int k = 2; k < n; k++) {
            int i = slot_of[k];
            conn_t *c = s->conns[i];
            if (!c || c->fd != fds[k].fd) continue;
            if (fds[k].revents & (POLLIN | POLLHUP | POLLERR)) {
                if (!read_conn(s, c)) c->closing = true;
            }
        }
        for (int i = 0; i < MAX_CONNS; i++) {
            if (s->conns[i] && s->conns[i]->closing) close_conn(s, i);
        }
        if (fds[0].revents & POLLIN) accept_one(s);
    }
    return NULL;
}

esp_err_t httpd_start(httpd_handle_t *handle, const httpd_config_t *config)
{
    server_t *s = calloc(1, sizeof(*s));
    if (!s) return ESP_ERR_NO_MEM;
    s->cfg = *config;
    pthread_mutex_init(&s->work_lock, NULL);
    signal(SIGPIPE, SIG_IGN);
    if (pipe(s->wake) != 0) return ESP_FAIL;
    fcntl(s->wake[0], F_SETFL, O_NONBLOCK);
    fcntl(s->wake[1], F_SETFL, O_NONBLOCK);

    s->listen_fd = socket(AF_INET6, SOCK_STREAM, 0);
    bool v6 = s->listen_fd >= 0;
    if (!v6) s->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (s->listen_fd < 0) return ESP_FAIL;
    fcntl(s->listen_fd, F_SETFD, FD_CLOEXEC);
    int one = 1, zero = 0;
    setsockopt(s->listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    int rc;
    if (v6) {
        setsockopt(s->listen_fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));   // IPv4 too
        struct sockaddr_in6 a = {.sin6_family = AF_INET6, .sin6_port = htons(config->server_port),
                                 .sin6_addr = in6addr_any};
        rc = bind(s->listen_fd, (struct sockaddr *)&a, sizeof(a));
    } else {
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(config->server_port),
                                .sin_addr.s_addr = htonl(INADDR_ANY)};
        rc = bind(s->listen_fd, (struct sockaddr *)&a, sizeof(a));
    }
    if (rc != 0 || listen(s->listen_fd, 8) != 0) {
        ESP_LOGE(TAG, "can't listen on port %u: %s", config->server_port, strerror(errno));
        close(s->listen_fd);
        return ESP_FAIL;
    }
    pthread_t th;
    if (pthread_create(&th, NULL, server_main, s) != 0) return ESP_FAIL;
    pthread_detach(th);
    *handle = s;
    return ESP_OK;
}

esp_err_t httpd_register_uri_handler(httpd_handle_t handle, const httpd_uri_t *uri)
{
    server_t *s = handle;
    if (s->handler_count >= MAX_HANDLERS) return ESP_ERR_NO_MEM;
    s->handlers[s->handler_count++] = *uri;
    return ESP_OK;
}
