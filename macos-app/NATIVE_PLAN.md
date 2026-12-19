# Moving the companion to Swift, step by step

The hub takes one companion connection. DeskHub.app now holds it (`HubBridge`) and
runs a local relay on 127.0.0.1; the Python companion connects there instead
(`DESKHUB_HUB_HOST`) and its messages pass through unchanged. Each step below moves
one feature into Swift: the app starts sending that message type itself and adds the
type to `HubBridge.ownedTypes`, so Python's copy is dropped (and hub replies of that
kind go to Swift). Python keeps working for everything not moved yet, and running
`python -m deskhub` in a terminal still talks to the hub directly.

| Step | Moves to Swift | Message types | State |
|---|---|---|---|
| 1 | Hub connection, link status, relay | (none) | done |
| 2 | CPU / GPU / RAM / disk / network, temperature, fans | `stats` | done (`MacStats`) |
| 3 | Now playing + cover art, media keys | `media`, `ART1` | done (`MacMedia`) |
| 4 | Calendar (EventKit, all Calendar.app accounts; Python's ICS/CalDAV feeds merged in) | `events` | done (`MacCalendar`) |
| 5 | Shortcuts tiles, Focus, mic/volume/lock tiles | `tiles`, `tile_state` | done (`Board`) |
| 6 | Display sleep | `pc_power` | done (`Board`) |
| 7 | Layout / home (settings page still Python) | `layout`, `home` | done (`Board`, `Pages`) |
| 8+ | Claude/Codex limits and alerts, printers, media servers, GitHub, internet | `ai`, `alert`, `printer`, `media_server`, `github`, `net` | |

When the last step lands, the Python engine and `uv` are no longer needed.
