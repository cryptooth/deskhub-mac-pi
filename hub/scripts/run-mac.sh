#!/usr/bin/env bash
# The hub in a window on your Mac (to try the screens next to the companion).
#
#   brew install cmake sdl2
#   hub/scripts/run-mac.sh
#
# Then in DeskHub.app's settings (companion/config.toml): host "localhost:8080", token = the one below.
set -euo pipefail
HUB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF="$HOME/.config/deskhub/hub.conf"
if [[ ! -f "$CONF" ]]; then
  mkdir -p "$(dirname "$CONF")"
  TOKEN=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)
  cat > "$CONF" <<C
token = $TOKEN
city = Istanbul
latitude = 41.0082
longitude = 28.9784
clock_24h = yes
fahrenheit = no
port = 8080
backend = sdl
window_scale = 1
C
  echo "Created $CONF (token $TOKEN)"
fi
cmake -S "$HUB" -B "$HUB/build-mac" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$HUB/build-mac" -j "$(sysctl -n hw.ncpu)"
exec "$HUB/build-mac/deskhub-hub" --config "$CONF" "$@"
