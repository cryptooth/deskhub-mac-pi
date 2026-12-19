# Moving the companion to Swift (done)

DeskHub.app replaced the Python companion step by step. While the move was under way
the app held the hub link and relayed the Python companion through 127.0.0.1; each step
moved one feature into Swift. All steps are done and the Python companion was removed
from this fork, together with the relay.

| Step | Moved to Swift | Message types |
|---|---|---|
| 1 | Hub connection, link status | (none) |
| 2 | CPU / GPU / RAM / disk / network, temperature, fans | `stats` |
| 3 | Now playing + cover art, media keys | `media`, `ART1` |
| 4 | Calendar (EventKit; ICS and iCloud CalDAV feeds) | `events` |
| 5 | Shortcut tiles, Focus, mic/volume/lock tiles | `tiles`, `tile_state` |
| 6 | Display sleep | `pc_power` |
| 7 | Layout / Home | `layout`, `home` |
| 8 | Claude / Codex / Antigravity limits and alerts, Claude Code hooks | `ai`, `alert` |
| 9 | Bambu Lab printers (MQTT), internet and speed test, GitHub, games | `printer`, `net`, `github`, `steam`, `STM1` |
| 10 | Settings page (served by the app, config.toml edited in place) | (HTTP on 127.0.0.1) |

Not carried over (Windows-only or unused here): the Steam library, printers other than
Bambu Lab, Bambu cloud sign-in, Plex / Jellyfin, and the ESP32 firmware flashing tools.
