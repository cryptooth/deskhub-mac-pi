# Desk Hub for Linux (Raspberry Pi framebuffer + touch) and macOS (a window).
#
#   cmake -S hub -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j
#
# The screens, the companion protocol and the weather come from firmware/main,
# built unchanged on top of a small ESP-IDF compatibility layer (compat/).
cmake_minimum_required(VERSION 3.16)
project(deskhub_hub C ASM)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

set(FW_MAIN ${CMAKE_CURRENT_SOURCE_DIR}/../firmware/main)

if(APPLE)
  set(HUB_SDL_DEFAULT ON)
else()
  set(HUB_SDL_DEFAULT AUTO)
endif()
set(HUB_SDL ${HUB_SDL_DEFAULT} CACHE STRING "Build the SDL2 window backend (ON, OFF or AUTO)")

include(FetchContent)
set(FETCHCONTENT_QUIET ON)

# LVGL 9.2.2, as the firmware uses, with lv_conf.h from here.
set(LV_CONF_PATH ${CMAKE_CURRENT_SOURCE_DIR}/lv_conf.h CACHE STRING "" FORCE)
set(LV_CONF_INCLUDE_SIMPLE OFF CACHE BOOL "" FORCE)
set(CONFIG_LV_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(CONFIG_LV_BUILD_DEMOS OFF CACHE BOOL "" FORCE)
set(CONFIG_LV_USE_THORVG_INTERNAL OFF CACHE BOOL "" FORCE)
FetchContent_Declare(lvgl
  URL https://github.com/lvgl/lvgl/archive/refs/tags/v9.2.2.tar.gz)
FetchContent_MakeAvailable(lvgl)

FetchContent_Declare(cjson
  URL https://github.com/DaveGamble/cJSON/archive/refs/tags/v1.7.18.tar.gz)
FetchContent_GetProperties(cjson)
if(NOT cjson_POPULATED)
  FetchContent_Populate(cjson)
endif()

find_package(CURL REQUIRED)
find_package(Threads REQUIRED)

set(FONT_DIR ${FW_MAIN}/fonts)
configure_file(src/fonts.S.in ${CMAKE_CURRENT_BINARY_DIR}/fonts.S @ONLY)
set_property(SOURCE ${CMAKE_CURRENT_BINARY_DIR}/fonts.S APPEND PROPERTY OBJECT_DEPENDS
  ${FONT_DIR}/MaterialIcons-Regular.ttf ${FONT_DIR}/Inter-Medium.ttf ${FONT_DIR}/Inter-SemiBold.ttf)

add_executable(deskhub-hub
  # shared with the ESP32 firmware
  ${FW_MAIN}/display.c
  ${FW_MAIN}/hub_server.c
  ${FW_MAIN}/weather.c
  ${FW_MAIN}/ui.c
  ${FW_MAIN}/ui_home.c
  ${FW_MAIN}/ui_stats.c
  ${FW_MAIN}/ui_media.c
  ${FW_MAIN}/ui_calendar.c
  ${FW_MAIN}/ui_weather.c
  ${FW_MAIN}/ui_shortcuts.c
  ${FW_MAIN}/ui_claude.c
  ${FW_MAIN}/ui_printer.c
  ${FW_MAIN}/ui_alert.c
  ${FW_MAIN}/ui_timer.c
  ${FW_MAIN}/ui_games.c
  ${FW_MAIN}/ui_net.c
  ${FW_MAIN}/ui_github.c
  ${FW_MAIN}/ui_display.c
  ${FW_MAIN}/ui_ha.c
  ${FW_MAIN}/ui_sound.c
  ${FW_MAIN}/ui_saver.c
  ${FW_MAIN}/ui_update.c
  ${FW_MAIN}/logos.c
  # this host
  src/main.c
  src/config.c
  src/compat.c
  src/nvs_file.c
  src/httpd.c
  src/sha1.c
  src/http_client_curl.c
  src/board_host.c
  src/sound_host.c
  src/airplay_host.c
  src/net_host.c
  src/ota_host.c
  src/backend_fbdev.c
  src/backend_sdl.c
  src/touch_evdev.c
  ${CMAKE_CURRENT_BINARY_DIR}/fonts.S
  ${cjson_SOURCE_DIR}/cJSON.c
)

target_include_directories(deskhub-hub PRIVATE
  compat src ${FW_MAIN} ${cjson_SOURCE_DIR} ${lvgl_SOURCE_DIR})
target_link_libraries(deskhub-hub PRIVATE lvgl CURL::libcurl Threads::Threads m)

# hub_host.h first in every C file: the run-time settings behind CONFIG_HUB_*.
target_compile_options(deskhub-hub PRIVATE
  $<$<COMPILE_LANGUAGE:C>:-include ${CMAKE_CURRENT_SOURCE_DIR}/compat/hub_host.h>
  $<$<COMPILE_LANGUAGE:C>:-Wall -Wno-unused-function -Wno-format-truncation -Wno-unknown-warning-option>)
target_compile_definitions(deskhub-hub PRIVATE _GNU_SOURCE _DEFAULT_SOURCE DESKHUB_HOST)

include(CheckSymbolExists)
set(CMAKE_REQUIRED_DEFINITIONS -D_GNU_SOURCE -D_DEFAULT_SOURCE)
check_symbol_exists(strlcpy "string.h" HUB_HAVE_STRLCPY)
if(HUB_HAVE_STRLCPY)
  target_compile_definitions(deskhub-hub PRIVATE HUB_HAVE_STRLCPY)
endif()

if(NOT HUB_SDL STREQUAL "OFF")
  find_package(SDL2 QUIET)
  if(SDL2_FOUND)
    target_compile_definitions(deskhub-hub PRIVATE HUB_HAVE_SDL)
    if(TARGET SDL2::SDL2)
      target_link_libraries(deskhub-hub PRIVATE SDL2::SDL2)
    else()
      target_include_directories(deskhub-hub PRIVATE ${SDL2_INCLUDE_DIRS})
      target_link_libraries(deskhub-hub PRIVATE ${SDL2_LIBRARIES})
    endif()
    message(STATUS "deskhub-hub: SDL2 window backend on")
  elseif(HUB_SDL STREQUAL "ON")
    message(FATAL_ERROR "SDL2 not found (macOS: brew install sdl2)")
  else()
    message(STATUS "deskhub-hub: SDL2 not found, window backend off")
  endif()
endif()

install(TARGETS deskhub-hub RUNTIME DESTINATION bin)
