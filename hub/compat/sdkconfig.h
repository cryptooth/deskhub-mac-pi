// The firmware's build settings (Kconfig) come from the hub's config file at run
// time here; see hub/src/config.h and hub.conf.example.
#pragma once

#include "hub_host.h"

#define CONFIG_HUB_TOKEN (hub_cfg()->token)
#define CONFIG_HUB_HOSTNAME (hub_cfg()->hostname)
#define CONFIG_HUB_TZ (hub_cfg()->tz)
#define CONFIG_HUB_CITY (hub_cfg()->city)
#define CONFIG_HUB_LATITUDE (hub_cfg()->latitude)
#define CONFIG_HUB_LONGITUDE (hub_cfg()->longitude)
#define CONFIG_HUB_FAHRENHEIT (hub_cfg()->fahrenheit)
#define CONFIG_HUB_24H (hub_cfg()->clock_24h)
#define CONFIG_HUB_SCREEN_OFF_MIN (hub_cfg()->screen_off_min)
#define CONFIG_HUB_WIFI_SSID ""
#define CONFIG_HUB_WIFI_PASSWORD ""
