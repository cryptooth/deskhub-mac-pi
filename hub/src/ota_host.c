// ota.h for Linux / macOS: no firmware images here. The Pi hub updates with
// `git pull` and hub/scripts/install-pi.sh (or `deskhub-hub update`).
#include "ota.h"

static esp_err_t firmware_handler(httpd_req_t *req)
{
    return httpd_resp_send_err(req, HTTPD_501_METHOD_NOT_IMPLEMENTED,
                               "this hub runs on Linux/macOS: update it with deskhub-hub update");
}

void ota_register(httpd_handle_t server)
{
    static const httpd_uri_t fw = {.uri = "/firmware", .method = HTTP_POST, .handler = firmware_handler};
    httpd_register_uri_handler(server, &fw);
}

void ota_answer(bool allow)
{
    (void)allow;
}

void ota_mark_valid(void)
{
}
