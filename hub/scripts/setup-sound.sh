#!/usr/bin/env bash
# Optional: turn the Pi into an AirPlay speaker ("DeskHub") with a DAC hat, here an
# IQaudIO Pi-DAC+ feeding an amplifier. The Display page then shows a speaker button
# that opens the sound panel (bass, treble, loudness, small speakers).
#
#   sudo ~/deskhub/hub/scripts/setup-sound.sh            # Pi-DAC+ (iqaudio-dacplus)
#   sudo OVERLAY=hifiberry-dac ~/deskhub/hub/scripts/setup-sound.sh
#
# Backs up config.txt and shairport-sync.conf first. Reboot afterwards if the
# overlay was new.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0" >&2; exit 1; }
OVERLAY="${OVERLAY:-iqaudio-dacplus}"
STAMP=$(date +%Y%m%d-%H%M%S)

CONFIG=/boot/firmware/config.txt
[[ -f $CONFIG ]] || CONFIG=/boot/config.txt
REBOOT=0
if ! grep -q "^dtoverlay=$OVERLAY" "$CONFIG"; then
  cp "$CONFIG" "$CONFIG.bak-$STAMP"
  sed -i 's/^dtparam=audio=on/dtparam=audio=off/' "$CONFIG"   # the Pi's own analog out
  printf '\n# Sound hat for the DeskHub AirPlay speaker\ndtoverlay=%s\n' "$OVERLAY" >> "$CONFIG"
  REBOOT=1
fi

DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends shairport-sync alsa-utils >/dev/null

[[ -f /etc/shairport-sync.conf ]] && cp /etc/shairport-sync.conf "/etc/shairport-sync.conf.bak-$STAMP"
cat > /etc/shairport-sync.conf <<'CONF'
// DeskHub: an AirPlay speaker on the sound hat (hub/scripts/setup-sound.sh).
// Volume is done in software (loudness needs it); the DAC stays at a fixed level.
// Bass, treble, loudness and the high-pass are set live by deskhub-hub over D-Bus
// (Display page > speaker button); these are only the values before it does.
general = {
  name = "DeskHub";
  output_backend = "alsa";
  volume_range_db = 50;
};
alsa = {
  output_device = "hw:0";
};
metadata = {
  enabled = "yes";
  include_cover_art = "yes";
  pipe_name = "/tmp/shairport-sync-metadata";
};
sessioncontrol = {
  session_timeout = 20;
};
dsp = {
  loudness = "yes";
  loudness_reference_volume_db = -20.0;
};
CONF
systemctl enable shairport-sync >/dev/null 2>&1
systemctl restart shairport-sync || true

# A fixed, safe DAC level (Pi-DAC+ controls; other hats may name them differently).
amixer -c 0 -q -- sset Digital -6dB 2>/dev/null || true
amixer -c 0 -q sset Analogue 0 2>/dev/null || true
amixer -c 0 -q sset 'Analogue Playback Boost' 0 2>/dev/null || true
alsactl store 2>/dev/null || true

echo "DeskHub AirPlay speaker set up."
[[ $REBOOT -eq 1 ]] && echo "Reboot now for the sound hat: sudo reboot"
exit 0
