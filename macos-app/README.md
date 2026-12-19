# DeskHub.app (macOS menu bar)

A small Swift app that lives in the menu bar and runs the Python companion
(`companion/`, `python -m deskhub`) for you:

- starts it when the app opens, restarts it if it stops, stops it on quit;
- shows whether the screen is connected (a dot on the icon when it is not);
- shows the hub's screen live in the menu (click on it to tap the hub);
- edits `[hub]` host, token and kind in `companion/config.toml`;
- opens the companion's full settings page (widgets, pages);
- launch at login (with the app in `~/Applications` or `/Applications`);
- log window.

## Build

Needs Xcode (or the Command Line Tools) and macOS 14+.

```sh
cd macos-app
scripts/build-app.sh --install   # builds build.noindex/DeskHub.app, copies it to /Applications, opens it
```

The companion itself is set up as before (`cd companion && uv sync`, and
`brew install ungive/media-control/media-control` for now playing). The app runs
`companion/.venv/bin/python` when it exists, otherwise `uv run`.

If the companion's own LaunchAgent (`com.deskhub.companion`) is installed, the
settings window offers to remove it, since the app now does that job.

`scripts/draw_icon.py` (Pillow) draws `Resources/AppIcon-1024.png` and the menu-bar template images.
