#!/usr/bin/env bash
# Optional: turn the Pi into an AirPlay speaker ("DeskHub") with a DAC hat, here an
# IQaudIO Pi-DAC+ feeding an amplifier. The Display page then shows a speaker button
# that opens the sound panel (bass, treble, loudness, small speakers, alert chimes),
# and what plays over AirPlay shows on the Media page with its cover.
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
  output_device = "deskhub";   // the dmix in /etc/asound.conf, shared with the hub's chimes
};
metadata = {
  enabled = "yes";
  include_cover_art = "yes";
  pipe_name = "/tmp/shairport-sync-metadata";
  // Outside /tmp, which deskhub-hub's service can't see (it shows the cover).
  cover_art_cache_directory = "/var/cache/shairport-sync/coverart";
};
sessioncontrol = {
  session_timeout = 20;
};
dsp = {
  loudness = "yes";
  loudness_reference_volume_db = -20.0;
};
CONF
install -d -o shairport-sync -g shairport-sync -m 755 /var/cache/shairport-sync /var/cache/shairport-sync/coverart

# One mixer on the hat, so the hub's alert chimes can play over AirPlay music.
[[ -f /etc/asound.conf ]] && cp /etc/asound.conf "/etc/asound.conf.bak-$STAMP"
cat > /etc/asound.conf <<'ASOUND'
# DeskHub: Shairport Sync and deskhub-hub both play to "deskhub" (hub/scripts/setup-sound.sh).
pcm.deskhub {
  type plug
  slave.pcm "deskhubmix"
}
pcm.deskhubmix {
  type dmix
  ipc_key 4711
  ipc_perm 0666
  slave {
    pcm "hw:0,0"
    rate 44100
    format S16_LE
    channels 2
    period_size 1024
    buffer_size 8192
  }
}
ASOUND

# The hub plays chimes as its own user: it needs the audio group.
if ! grep -q "SupplementaryGroups=.*audio" /etc/systemd/system/deskhub-hub.service 2>/dev/null; then
  sed -i 's/^SupplementaryGroups=\(.*\)$/SupplementaryGroups=\1 audio/' /etc/systemd/system/deskhub-hub.service
  systemctl daemon-reload
  systemctl restart deskhub-hub || true
fi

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
