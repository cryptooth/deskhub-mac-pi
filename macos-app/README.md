# DeskHub.app (macOS menu bar)

The Mac side of Desk Hub, all in Swift (no Python, no `uv`). It holds the hub's
WebSocket and sends it everything:

| Board page / widget | Source in the app |
|---|---|
| Stats: CPU, GPU, RAM, disk, network, temperature, fans | `MacStats` (host_processor_info, IOAccelerator, IOHID sensors, SMC) |
| Stats: Internet view, speed test | `NetStats` (TCP probes, speed.cloudflare.com) |
| Calendar | `MacCalendar` (EventKit: every Calendar.app account) + `CalendarFeeds` (ICS links, iCloud CalDAV in `[[calendar.feeds]]`) |
| Now playing, cover, media keys | `MacMedia` (`media-control`, or Music/Spotify by AppleScript) |
| Layout, Home grid, shortcut tiles, display sleep | `Board` |
| AI: Claude / Codex / Antigravity usage and limits, waiting alerts | `AIUsage`, plus the `deskhub-hook` command for Claude Code hooks |
| 3D printer (Bambu Lab, LAN or cloud) | `Printers` over MQTT (`MQTT.swift`) |
| GitHub contributions | `GitHubContrib` (GraphQL, token in the keychain) |
| Games (`[[games]]` in config.toml) | `Games` |
| Settings page (browser) | `SettingsServer`, `SettingsModel`, `SettingsActions`; edits config.toml in place with `TOMLEdit` |

Settings live in `companion/config.toml` of the checkout (the app's Settings window picks
the folder); secrets (GitHub token, printer access codes, iCloud app passwords) in the
login keychain. The app's log is in the Logs window and `~/.deskhub/deskhub.log`.

## Build

### Xcode (signed, notarized)

Open `macos-app/DeskHub.xcodeproj`. In the **DeskHub** target → Signing & Capabilities pick
your team (Developer ID). Hardened runtime is on, with the two exceptions the app needs
(`Resources/DeskHub.entitlements`: Apple Events for Music/Spotify, Calendars); App Sandbox
is off (the app reads sensors, other apps' state and Claude's files). Then
Product → Archive → Distribute App → Direct Distribution, which notarizes and exports.

The project builds two targets: the app and `deskhub-hook`, which is copied into
`DeskHub.app/Contents/MacOS` and signed with it. Sources are synchronized folders
(`Sources/DeskHub`, `Sources/deskhub-hook`), so new Swift files need no project edit.
The settings page (`Resources/settings`) and the board's fonts (`firmware/main/fonts`)
are copied into `Contents/Resources/settings`.

A signed build keeps its Calendar and keychain permissions across updates, unlike the
ad hoc build below.

### Script (ad hoc, for development)

Needs Xcode (or the Command Line Tools) and macOS 14+.

```sh
cd macos-app
scripts/build-app.sh --install   # builds build.noindex/DeskHub.app, copies it to /Applications, opens it
```

For now playing from every app: `brew install ungive/media-control/media-control`.

The build is signed ad hoc, so macOS treats each new build as a new app: Calendar access
and keychain "Always Allow" are asked for again after a rebuild.

If the old Python companion's LaunchAgent (`com.deskhub.companion`) is installed, the
settings window offers to remove it.

`Resources/settings/` is the settings page (HTML/JS/CSS) and `meta.json`, the page's
choices (pages, widgets, icons, tile actions). `scripts/draw_icon.py` (Pillow) draws
`Resources/AppIcon-1024.png` and the menu-bar template images.
