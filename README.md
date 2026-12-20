# Desk Hub for Raspberry Pi and macOS

A desk display on a **Raspberry Pi with a touch screen**, fed by a native **macOS menu-bar app**.
It shows your Mac's load, your calendar, what's playing, your Claude Code / Codex / Antigravity
limits, your 3D printer, your internet connection and GitHub activity, and gives you a grid of
buttons that run things on your Mac.

> **Based on [Desk Hub](https://github.com/zacharyinserra/deskhub) by [Zachary Inserra](https://github.com/zacharyinserra)**
> (MIT license). The screens and the ESP32 firmware are his work; this fork runs them on a
> Raspberry Pi and replaces the Windows companion with a Swift app for the Mac.
> The original README is kept in [docs/UPSTREAM_README.md](docs/UPSTREAM_README.md).

<p align="center"><img src="docs/screenshots-pi/home.png" width="640" alt="Home"></p>

## Download

**[DeskHub.app for macOS](../../releases/latest)**: signed with a Developer ID and notarized by Apple.
Unzip, move it to Applications, open it. macOS 14 or later, Apple Silicon or Intel.

## What it shows

<table>
<tr>
<td width="50%" valign="top"><img src="docs/screenshots-pi/stats.png" width="100%"><br><b>Mac stats</b>: CPU with temperature and fan speed, GPU, RAM, disk, network, a one-minute chart</td>
<td width="50%" valign="top"><img src="docs/screenshots-pi/internet.png" width="100%"><br><b>Internet</b>: latency, jitter, loss, uptime, data used, speed test</td>
</tr>
<tr>
<td width="50%" valign="top"><img src="docs/screenshots-pi/ai.png" width="100%"><br><b>AI usage</b>: Claude Code (live 5-hour and weekly limits), Codex, Antigravity; alerts when a session waits for you</td>
<td width="50%" valign="top"><img src="docs/screenshots-pi/calendar.png" width="100%"><br><b>Calendar</b>: every account in Calendar.app, plus ICS links and iCloud CalDAV</td>
</tr>
<tr>
<td width="50%" valign="top"><img src="docs/screenshots-pi/media.png" width="100%"><br><b>Now playing</b>: any app (via <code>media-control</code>), with cover and controls</td>
<td width="50%" valign="top"><img src="docs/screenshots-pi/printer.png" width="100%"><br><b>3D printer</b>: Bambu Lab over the LAN (MQTT): state, temperatures, filament</td>
</tr>
<tr>
<td width="50%" valign="top"><img src="docs/screenshots-pi/weather.png" width="100%"><br><b>Weather</b>: fetched by the Pi itself, works with the Mac off</td>
<td width="50%" valign="top"><img src="docs/screenshots-pi/shortcuts.png" width="100%"><br><b>Shortcuts</b>: key combos, apps, URLs, Shortcuts.app, volume, mic, lock</td>
</tr>
<tr>
<td width="50%" valign="top"><img src="docs/screenshots-pi/display.png" width="100%"><br><b>Display</b>: brightness, night dimming, screen off, rotate 180°</td>
<td width="50%" valign="top"><img src="docs/screenshots-pi/homeassistant.png" width="100%"><br><b>Home Assistant</b>: your entities on a 6 × 4 grid you lay out in settings; tap to switch, sliders, thermostat (demo data)</td>
</tr>
</table>

Also: a timer/Pomodoro, a games page, GitHub contributions, a configurable 5×3 Home grid,
and the screen sleeping with your Mac's display.

## How it fits together

```
 Mac: DeskHub.app (Swift)  ── WebSocket ws://deskhub.local/ws ──▶  Raspberry Pi: deskhub-hub (C + LVGL)
 stats, calendar, media, AI limits,                                draws straight to the touch screen,
 printer, tiles, settings page                                     fetches the weather itself
```

- **`hub/`** builds the original firmware's screens (`firmware/main/ui*.c`) for Linux and macOS
  with a small ESP-IDF compatibility layer (FreeRTOS → pthreads, NVS → files, HTTP/WebSocket server,
  libcurl). Displays: fbdev + evdev touch on the Pi, an SDL window on the Mac, or headless.
- **`macos-app/`** is the Mac side: a menu-bar app with the connection state, a live view of the
  screen (click to tap it), the hub's address and token, a log window, and a settings page in your
  browser for pages, Home layout, shortcuts, calendars, printers and games. Details in
  [macos-app/README.md](macos-app/README.md).
- **`firmware/`** is the original ESP32 firmware; the ESP32 board keeps working too.

## Set up

**1. The Pi** (Pi 3 or newer, Raspberry Pi OS Lite 64-bit, official 7" touch display), over SSH:

```sh
sudo apt-get install -y git
git clone https://github.com/cryptooth/deskhub-mac-pi.git ~/deskhub
sudo ~/deskhub/hub/scripts/install-pi.sh
```

It installs the packages, builds `deskhub-hub`, asks for your city, units and clock, installs the
service and prints the **address and token**. Reboot once.

**2. The Mac**: install [DeskHub.app](../../releases/latest), then optionally
`brew install ungive/media-control/media-control` for now playing from every app. Open the menu-bar
icon → **Settings…**: kind *Raspberry Pi*, address `deskhub.local`, the token from step 1.
**Widgets and pages…** opens the full settings page.

macOS asks once for **Calendars** and **Keychain** access (GitHub token, printer access codes);
key-combo shortcuts need **Accessibility**. Claude Code alerts: settings page → AI → *Install hooks*.

**3. Optional: an AirPlay speaker.** With a DAC hat (tried with an IQaudIO Pi-DAC+) and an
amplifier, `sudo ~/deskhub/hub/scripts/setup-sound.sh` makes the Pi an AirPlay speaker called
*DeskHub*. The Display page then gets a speaker button for bass, treble, loudness and a
small-speaker filter (heard while music plays) and alert chimes (Claude Code, timer, 3D print,
calendar). Whatever plays over AirPlay shows on the Media page with its cover, and its buttons
control the phone or Mac that is playing.

More detail, in Turkish: [PI_VE_MAC.md](PI_VE_MAC.md).

## Build from source

- Pi or Mac hub: `hub/scripts/install-pi.sh`, or `hub/scripts/run-mac.sh` for an 800×480 window on the Mac.
- Mac app: open `macos-app/DeskHub.xcodeproj` (Archive → Direct Distribution for a notarized build),
  or `macos-app/scripts/build-app.sh --install` for a quick ad hoc build.

## Credits and license

Desk Hub was created by **[Zachary Inserra](https://github.com/zacharyinserra)**:
[github.com/zacharyinserra/deskhub](https://github.com/zacharyinserra/deskhub). The Raspberry Pi
hub, the macOS app and the other changes in this fork are by Kayhan Belek. Both are under the
MIT license ([LICENSE](LICENSE)). Fonts: Inter (OFL) and Material Icons (Apache 2.0), in `firmware/main/fonts`.
