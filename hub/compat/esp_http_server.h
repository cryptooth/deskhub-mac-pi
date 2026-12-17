// The part of ESP-IDF's esp_http_server that the hub uses, on POSIX sockets
// (hub/src/httpd.c): plain HTTP/1.1 requests and web sockets on one port.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "esp_err.h"

typedef void *httpd_handle_t;

enum { HTTP_DELETE = 0, HTTP_GET = 1, HTTP_HEAD = 2, HTTP_POST = 3, HTTP_PUT = 4, HTTP_WS_FRAME = 100 };
typedef int httpd_method_t;

typedef struct httpd_req {
    httpd_handle_t handle;
    int method;
    char uri[512];
    size_t content_len;
    void *aux;          // the connection
    void *user_ctx;
    void *sess_ctx;
} httpd_req_t;

typedef struct {
    const char *uri;
    httpd_method_t method;
    esp_err_t (*handler)(httpd_req_t *r);
    void *user_ctx;
    bool is_websocket;
} httpd_uri_t;

typedef void (*httpd_close_func_t)(httpd_handle_t hd, int sockfd);
typedef void (*httpd_work_fn_t)(void *arg);

typedef struct {
    uint16_t server_port;
    uint32_t stack_size;
    uint16_t max_open_sockets;
    uint16_t max_uri_handlers;
    bool lru_purge_enable;
    httpd_close_func_t close_fn;
} httpd_config_t;

#define HTTPD_DEFAULT_CONFIG()                                                          \
    {                                                                                   \
        .server_port = (uint16_t)hub_cfg()->port, .stack_size = 4096, .max_open_sockets = 7,                   \
        .max_uri_handlers = 16, .lru_purge_enable = false, .close_fn = NULL,            \
    }

typedef enum {
    HTTPD_WS_TYPE_CONTINUE = 0x0,
    HTTPD_WS_TYPE_TEXT = 0x1,
    HTTPD_WS_TYPE_BINARY = 0x2,
    HTTPD_WS_TYPE_CLOSE = 0x8,
    HTTPD_WS_TYPE_PING = 0x9,
    HTTPD_WS_TYPE_PONG = 0xA,
} httpd_ws_type_t;

typedef struct {
    bool final;
    bool fragmented;
    httpd_ws_type_t type;
    uint8_t *payload;
    size_t len;
} httpd_ws_frame_t;

typedef enum {
    HTTPD_400_BAD_REQUEST = 400,
    HTTPD_403_FORBIDDEN = 403,
    HTTPD_404_NOT_FOUND = 404,
    HTTPD_408_REQ_TIMEOUT = 408,
    HTTPD_500_INTERNAL_SERVER_ERROR = 500,
    HTTPD_501_METHOD_NOT_IMPLEMENTED = 501,
} httpd_err_code_t;

#define HTTPD_SOCK_ERR_FAIL -1
#define HTTPD_SOCK_ERR_INVALID -2
#define HTTPD_SOCK_ERR_TIMEOUT -3

esp_err_t httpd_start(httpd_handle_t *handle, const httpd_config_t *config);
esp_err_t httpd_register_uri_handler(httpd_handle_t handle, const httpd_uri_t *uri);

esp_err_t httpd_resp_set_type(httpd_req_t *r, const char *type);
esp_err_t httpd_resp_set_status(httpd_req_t *r, const char *status);
esp_err_t httpd_resp_send(httpd_req_t *r, const char *buf, ssize_t len);
esp_err_t httpd_resp_sendstr(httpd_req_t *r, const char *str);
esp_err_t httpd_resp_send_chunk(httpd_req_t *r, const char *buf, ssize_t len);
esp_err_t httpd_resp_send_err(httpd_req_t *r, httpd_err_code_t error, const char *msg);

int httpd_req_recv(httpd_req_t *r, char *buf, size_t len);
size_t httpd_req_get_url_query_len(httpd_req_t *r);
esp_err_t httpd_req_get_url_query_str(httpd_req_t *r, char *buf, size_t len);
esp_err_t httpd_query_key_value(const char *qry, const char *key, char *val, size_t val_size);
int httpd_req_to_sockfd(httpd_req_t *r);

esp_err_t httpd_ws_recv_frame(httpd_req_t *r, httpd_ws_frame_t *frame, size_t max_len);
esp_err_t httpd_ws_send_frame_async(httpd_handle_t hd, int fd, httpd_ws_frame_t *frame);
esp_err_t httpd_queue_work(httpd_handle_t handle, httpd_work_fn_t work, void *arg);
esp_err_t httpd_sess_trigger_close(httpd_handle_t handle, int sockfd);

esp_err_t httpd_req_async_handler_begin(httpd_req_t *r, httpd_req_t **out);
esp_err_t httpd_req_async_handler_complete(httpd_req_t *r);
