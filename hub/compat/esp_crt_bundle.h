#pragma once

#include "esp_err.h"

// libcurl uses the system's CA certificates.
#define esp_crt_bundle_attach NULL
