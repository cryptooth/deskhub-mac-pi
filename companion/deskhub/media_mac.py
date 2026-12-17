"""Now playing on macOS: any app (Music, Spotify, Safari/YouTube, Podcasts...) through
`media-control` (brew install media-control), else Music and Spotify over AppleScript.

macOS 15.4 and later only let Apple-signed programs read the system's Now Playing
info directly; media-control gets around that with a helper Apple's perl can load.
"""
import asyncio
import base64
import json
import os
import logging
import shutil
import subprocess
import time
import zlib

from .media import to_rgb565_frame
from .text import ascii_fold

log = logging.getLogger(__name__)

_BUNDLES = {
    "com.apple.music": "Music",
    "com.spotify.client": "Spotify",
    "com.apple.safari": "Safari",
    "com.google.chrome": "Chrome",
    "org.mozilla.firefox": "Firefox",
    "com.microsoft.edgemac": "Edge",
    "com.brave.browser": "Brave",
    "company.thebrowser.browser": "Arc",
    "com.apple.podcasts": "Podcasts",
    "com.apple.tv": "TV",
    "org.videolan.vlc": "VLC",
    "com.apple.quicktimeplayerx": "QuickTime",
    "com.tidal.desktop": "TIDAL",
    "com.hnc.discord": "Discord",
}

# One line per field, so titles with commas survive. Empty output = nothing playing.
_APPLESCRIPT = '''
on run argv
  set appName to item 1 of argv
  if application appName is not running then return ""
  using terms from application "Music"
    tell application appName
      if player state is stopped then return ""
      set t to current track
      set out to (name of t) & linefeed & (artist of t) & linefeed & (album of t) & linefeed
      set out to out & (player position as string) & linefeed
      if appName is "Spotify" then
        set out to out & ((duration of t) / 1000 as string) & linefeed
      else
        set out to out & (duration of t as string) & linefeed
      end if
      set out to out & (player state is playing as string)
      return out
    end tell
  end using terms from
end run
'''

_AS_COMMANDS = {"toggle": "playpause", "next": "next track", "prev": "previous track"}


def _source(bundle: str) -> str:
    low = (bundle or "").lower()
    if low in _BUNDLES:
        return _BUNDLES[low]
    name = low.rsplit(".", 1)[-1]
    return ascii_fold(name.title(), 24) or "Media"


def _run(args: list[str], timeout: float = 4) -> str:
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.SubprocessError) as e:
        log.debug("%s failed: %s", args[0], e)
        return ""


class MacMedia:
    def __init__(self):
        self._tool = shutil.which("media-control") or next(
            (p for p in ("/opt/homebrew/bin/media-control", "/usr/local/bin/media-control")
             if os.path.exists(p)), None)
        self._key = None
        self._art_id = 0
        self._art_frame = None
        self._as_app = None     # the AppleScript player last seen playing

    async def start(self):
        if self._tool:
            log.info("now playing: %s", self._tool)
        else:
            log.warning("media-control not found (brew tap ungive/media-control && brew install media-control); "
                        "only Music and Spotify will show on the Media page")

    # ---- reading ---------------------------------------------------------

    def _read_tool(self) -> dict | None:
        out = _run([self._tool, "get", "--now"])
        try:
            info = json.loads(out) if out.strip() else None
        except ValueError:
            return None
        return info if isinstance(info, dict) and info.get("title") else None

    def _read_applescript(self) -> dict | None:
        for app in ("Spotify", "Music"):
            out = _run(["osascript", "-e", _APPLESCRIPT, app])
            lines = out.rstrip("\n").split("\n")
            if len(lines) < 6 or not lines[0]:
                continue
            def num(s):
                try:
                    return float(s.replace(",", "."))
                except ValueError:
                    return 0.0
            self._as_app = app
            return {"title": lines[0], "artist": lines[1], "album": lines[2],
                    "elapsedTimeNow": num(lines[3]), "duration": num(lines[4]),
                    "playing": lines[5].strip() == "true",
                    "bundleIdentifier": "com.spotify.client" if app == "Spotify" else "com.apple.Music"}
        return None

    def _read(self) -> dict | None:
        return self._read_tool() if self._tool else self._read_applescript()

    async def snapshot(self) -> tuple[dict, bytes | None]:
        info = await asyncio.to_thread(self._read)
        if not info:
            return {"type": "media", "active": False}, None
        dur = float(info.get("duration") or 0)
        pos = info.get("elapsedTimeNow")
        if pos is None:
            pos = float(info.get("elapsedTime") or 0)
            ts = info.get("timestamp")
            if info.get("playing") and isinstance(ts, (int, float)) and ts > 1e9:
                pos += max(0.0, time.time() - ts)
        pos = float(pos or 0)
        if dur > 0:
            pos = min(pos, dur)

        new_frame = None
        key = (info.get("title"), info.get("artist"), info.get("album"))
        art_b64 = info.get("artworkData")
        if key != self._key or (art_b64 and not self._art_id):
            if key != self._key:
                self._key = key
                self._art_id, self._art_frame = 0, None
            if art_b64:
                try:
                    raw = base64.b64decode(art_b64)
                    art_id = (zlib.crc32(raw) & 0x7FFFFFFF) or 1
                    self._art_frame = await asyncio.to_thread(to_rgb565_frame, art_id, raw)
                    self._art_id = art_id
                    new_frame = self._art_frame
                except Exception as e:
                    log.info("could not read cover art: %s", e)

        msg = {
            "type": "media",
            "active": True,
            "playing": bool(info.get("playing")),
            "title": ascii_fold(info.get("title") or "", 120),
            "artist": ascii_fold(info.get("artist") or "", 90),
            "album": ascii_fold(info.get("album") or "", 90),
            "source": _source(info.get("parentApplicationBundleIdentifier") or info.get("bundleIdentifier") or ""),
            "pos": int(pos),
            "dur": int(dur),
            "can_seek": dur > 0,
            "art_id": self._art_id,
        }
        return msg, new_frame

    def current_art(self) -> bytes | None:
        return self._art_frame

    # ---- control ---------------------------------------------------------

    def _command(self, cmd: str, value: int):
        if self._tool:
            args = {"toggle": ["toggle-play-pause"], "next": ["next-track"], "prev": ["previous-track"],
                    "seek": ["seek", str(int(value))]}.get(cmd)
            if args:
                _run([self._tool, *args])
            return
        app = self._as_app or "Music"
        if cmd in _AS_COMMANDS:
            _run(["osascript", "-e", f'tell application "{app}" to {_AS_COMMANDS[cmd]}'])
        elif cmd == "seek":
            _run(["osascript", "-e", f'tell application "{app}" to set player position to {int(value)}'])

    async def command(self, cmd: str, value: int = 0):
        await asyncio.to_thread(self._command, cmd, value)
        return None
