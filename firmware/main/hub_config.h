// Build settings (Kconfig.projbuild) with defaults for the yes/no ones: Kconfig
// leaves a "n" bool undefined, and the code tests them with plain if (...).
#pragma once

#include "sdkconfig.h"

#ifndef CONFIG_HUB_24H
#define CONFIG_HUB_24H 0
#endif
#ifndef CONFIG_HUB_FAHRENHEIT
#define CONFIG_HUB_FAHRENHEIT 0
#endif
