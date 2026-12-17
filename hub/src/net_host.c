// net.h for Linux / macOS: the operating system runs Wi-Fi, the clock (NTP) and
// <hostname>.local (avahi / Bonjour). This only reports on them.
#include "net.h"

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "esp_log.h"
#include "hub_config.h"

static char s_ip[INET_ADDRSTRLEN];

void net_start(void)
{
    if (CONFIG_HUB_TZ[0]) {
        setenv("TZ", CONFIG_HUB_TZ, 1);
    }
    tzset();
    if (net_connected()) ESP_LOGI("net", "ip %s", s_ip);
}

bool net_connected(void)
{
    struct ifaddrs *list, *it;
    if (getifaddrs(&list) != 0) return false;
    bool found = false;
    for (it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || it->ifa_addr->sa_family != AF_INET) continue;
        if ((it->ifa_flags & IFF_LOOPBACK) || !(it->ifa_flags & IFF_UP)) continue;
        inet_ntop(AF_INET, &((struct sockaddr_in *)it->ifa_addr)->sin_addr, s_ip, sizeof(s_ip));
        found = true;
        break;
    }
    freeifaddrs(list);
    if (!found) s_ip[0] = 0;
    return found;
}

bool net_time_valid(void)
{
    return time(NULL) > 1700000000;
}

const char *net_ip(void)
{
    net_connected();
    return s_ip;
}
