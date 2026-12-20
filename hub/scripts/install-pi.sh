#!/usr/bin/env bash
# Desk Hub on a Raspberry Pi (Raspberry Pi OS Lite, 32 or 64 bit) with a touch screen.
#
#   git clone <this repo> ~/deskhub && sudo ~/deskhub/hub/scripts/install-pi.sh
#
# Builds deskhub-hub, asks for the city and units (first time only), and runs it as
# a service that starts at boot and draws straight onto the screen (no desktop).
# Run it again to update after `git pull` (or use: sudo deskhub-hub-update).
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HUB="$REPO/hub"
UPDATE=0
[[ "${1:-}" == "--update" ]] && UPDATE=1

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $0 $*" >&2
  exit 1
fi
say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

say "Packages"
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  build-essential cmake git ca-certificates libcurl4-openssl-dev python3 avahi-daemon >/dev/null

say "Building deskhub-hub (the first build takes 5-15 minutes on a Pi 3)"
MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
JOBS=$(( MEM_MB < 1500 ? 2 : $(nproc) ))
BUILD="$HUB/build"
sudo_user="${SUDO_USER:-root}"
# Build as the user who owns the checkout, so `git pull` keeps working.
run_as_owner() { if [[ "$sudo_user" != root ]]; then sudo -u "$sudo_user" "$@"; else "$@"; fi; }
run_as_owner cmake -S "$HUB" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release -DHUB_SDL=OFF >/dev/null
run_as_owner cmake --build "$BUILD" -j "$JOBS"
install -m 755 "$BUILD/deskhub-hub" /usr/local/bin/deskhub-hub
install -m 755 "$HUB/scripts/deskhub-hub-config" /usr/local/bin/deskhub-hub-config
cat > /usr/local/bin/deskhub-hub-update <<UPD
#!/bin/sh
# Pull the latest Desk Hub and rebuild the Pi hub.
set -e
cd "$REPO"
sudo -u "$sudo_user" git pull --ff-only
exec "$HUB/scripts/install-pi.sh" --update
UPD
chmod 755 /usr/local/bin/deskhub-hub-update

say "Service user"
if ! id deskhub >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /var/lib/deskhub --shell /usr/sbin/nologin deskhub
fi
for g in video input render tty; do getent group "$g" >/dev/null && usermod -aG "$g" deskhub; done

install -m 644 "$HUB/scripts/90-deskhub-backlight.rules" /etc/udev/rules.d/90-deskhub-backlight.rules
udevadm control --reload || true
udevadm trigger --subsystem-match=backlight || true

if [[ ! -f /etc/deskhub/hub.conf ]]; then
  say "Settings"
  /usr/local/bin/deskhub-hub-config < /dev/tty
fi
chown root:deskhub /etc/deskhub/hub.conf
chmod 640 /etc/deskhub/hub.conf

if [[ $UPDATE -eq 0 ]]; then
  say "Screen: no login prompt or cursor on the display"
  systemctl disable --now getty@tty1.service >/dev/null 2>&1 || true
  CMDLINE=/boot/firmware/cmdline.txt
  [[ -f $CMDLINE ]] || CMDLINE=/boot/cmdline.txt
  if [[ -f $CMDLINE ]]; then
    # Boot messages to tty3 (not shown) and only errors, so no text is left on the display.
    sed -i '1 s/\bconsole=tty1\b/console=tty3/' "$CMDLINE"
    for opt in vt.global_cursor_default=0 consoleblank=0 logo.nologo quiet loglevel=3; do
      grep -qw "$opt" "$CMDLINE" || sed -i "1 s/\$/ $opt/" "$CMDLINE"
    done
  fi

  if [[ "$(hostname)" == raspberrypi ]]; then
    say "Network name"
    read -r -p "Call this Pi 'deskhub' so the companion finds deskhub.local? [Y/n] " ans < /dev/tty || ans=y
    if [[ ! "$ans" =~ ^[Nn] ]]; then
      hostnamectl set-hostname deskhub
      sed -i 's/\braspberrypi\b/deskhub/g' /etc/hosts
    fi
  fi
fi

install -m 644 "$HUB/scripts/deskhub.avahi.service" /etc/avahi/services/deskhub.service
systemctl restart avahi-daemon || true

say "Service"
install -m 644 "$HUB/scripts/deskhub-hub.service" /etc/systemd/system/deskhub-hub.service
systemctl daemon-reload
systemctl enable deskhub-hub >/dev/null
systemctl restart deskhub-hub
sleep 2
systemctl --no-pager --lines=8 status deskhub-hub || true

IP=$(hostname -I 2>/dev/null | awk '{print $1}')
TOKEN=$(sed -n 's/^token *= *"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' /etc/deskhub/hub.conf | head -1)
cat <<DONE

Desk Hub is running.
  Address:  $(hostname).local  (or $IP)
  Token:    $TOKEN

On your Mac: open DeskHub.app (macos-app/scripts/build-app.sh --install),
then Settings: kind "Raspberry Pi", the address and the token above.

Settings: sudo deskhub-hub-config   Logs: journalctl -u deskhub-hub -f   Update: sudo deskhub-hub-update
DONE
if [[ $UPDATE -eq 0 ]]; then
  echo "Reboot once so the console settings take effect: sudo reboot"
fi
