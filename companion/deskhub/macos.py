"""macOS pieces of the companion: display sleep, speaker and mic mute, shortcut
actions, GPU load and the single-instance lock. Standard library only (ctypes into
CoreGraphics, osascript, ioreg)."""
import ctypes
import ctypes.util
import fcntl
import logging
import os
import pathlib
import plistlib
import re
import subprocess
import threading
import time

log = logging.getLogger(__name__)


def _osascript(script: str, timeout: float = 4) -> str:
    try:
        return subprocess.run(["osascript", "-e", script], capture_output=True, text=True,
                              timeout=timeout).stdout.strip()
    except (OSError, subprocess.SubprocessError) as e:
        log.debug("osascript failed: %s", e)
        return ""


# ---- one companion per user ---------------------------------------------------

_lock_file = None


def single_instance() -> bool:
    global _lock_file
    path = pathlib.Path.home() / ".deskhub" / "companion.lock"
    path.parent.mkdir(parents=True, exist_ok=True)
    _lock_file = open(path, "w")
    try:
        fcntl.flock(_lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except OSError:
        return False


def release_instance():
    global _lock_file
    if _lock_file:
        _lock_file.close()
        _lock_file = None


# ---- display sleep -------------------------------------------------------------

_cg = None


def display_asleep() -> bool | None:
    """True while the main display sleeps (CGDisplayIsAsleep), None if unknown."""
    global _cg
    try:
        if _cg is None:
            _cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics")
                              or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            _cg.CGMainDisplayID.restype = ctypes.c_uint32
            _cg.CGDisplayIsAsleep.argtypes = [ctypes.c_uint32]
            _cg.CGDisplayIsAsleep.restype = ctypes.c_bool
        return bool(_cg.CGDisplayIsAsleep(_cg.CGMainDisplayID()))
    except (OSError, AttributeError) as e:
        log.debug("CGDisplayIsAsleep: %s", e)
        return None


def screen_locked() -> bool:
    """True while the login window (lock screen) is up."""
    try:
        out = subprocess.run(["ioreg", "-n", "Root", "-d1", "-a"], capture_output=True, timeout=3).stdout
        root = plistlib.loads(out) if out else {}
        for s in root.get("IOConsoleUsers", []) or []:
            if s.get("CGSSessionScreenIsLocked"):
                return True
    except Exception as e:
        log.debug("lock state: %s", e)
    return False


def watch_display(on_change, stop: threading.Event, interval: float = 2.0):
    """Calls on_change(asleep) when the display sleeps or wakes (polls; macOS has no
    simple callback for this without an AppKit run loop)."""
    last = None
    while not stop.is_set():
        asleep = display_asleep()
        if asleep is not None and asleep != last:
            last = asleep
            on_change(asleep)
        stop.wait(interval)


# ---- speaker and mic -------------------------------------------------------------

_mic_restore = 75


def speaker_muted() -> bool | None:
    out = _osascript("output muted of (get volume settings)")
    return {"true": True, "false": False}.get(out)


def mic_muted() -> bool | None:
    out = _osascript("input volume of (get volume settings)")
    return int(out) == 0 if out.isdigit() else None


def toggle_mic() -> bool | None:
    """macOS has no mic mute switch: input volume 0, then back to what it was."""
    global _mic_restore
    out = _osascript("input volume of (get volume settings)")
    if not out.isdigit():
        return None
    vol = int(out)
    if vol > 0:
        _mic_restore = vol
        _osascript("set volume input volume 0")
        return True
    _osascript(f"set volume input volume {_mic_restore or 75}")
    return False


def read_states() -> dict[str, bool]:
    out = {}
    s, m = speaker_muted(), mic_muted()
    if s is not None:
        out["speaker_mute"] = s
    if m is not None:
        out["mic_mute"] = m
    return out


def volume(target: str):
    if target == "mute":
        _osascript("set volume output muted not (output muted of (get volume settings))")
    else:
        step = 6 if target == "up" else -6
        _osascript(f"set volume output volume ((output volume of (get volume settings)) + {step})")


def lock_screen():
    # Control-Command-Q, as in the Apple menu. Needs Accessibility for the terminal or
    # Python; without it, sleeping the display locks too when a password is required.
    out = subprocess.run(["osascript", "-e", 'tell application "System Events" to keystroke "q" '
                          'using {control down, command down}'], capture_output=True, timeout=5)
    if out.returncode != 0:
        subprocess.run(["pmset", "displaysleepnow"], check=False)


def open_target(target: str):
    """A file, folder, app (name or .app path) or URL."""
    path = os.path.expandvars(os.path.expanduser(target))
    if os.path.exists(path) or re.match(r"^[a-z][a-z0-9+.-]*://", path):
        subprocess.Popen(["open", path])
    else:
        subprocess.Popen(["open", "-a", path])


# ---- CPU and GPU -------------------------------------------------------------------

def cpu_name() -> str:
    try:
        name = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True,
                              timeout=2).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        name = ""
    return name or "Mac"


class MacGPU:
    """Apple GPU load and memory from the IOAccelerator's PerformanceStatistics
    (no sudo needed, unlike powermetrics)."""

    def __init__(self):
        self.name = ""
        self._at = 0.0
        self._last = None
        s = self._read()
        if s is not None:
            self.name = s.get("_name", "Apple GPU")

    def _read(self) -> dict | None:
        try:
            out = subprocess.run(["ioreg", "-r", "-d", "1", "-c", "IOAccelerator", "-a"], capture_output=True,
                                 timeout=3).stdout
            items = plistlib.loads(out) if out else []
        except Exception as e:
            log.debug("ioreg: %s", e)
            return None
        for it in items or []:
            perf = it.get("PerformanceStatistics")
            if isinstance(perf, dict) and "Device Utilization %" in perf:
                perf = dict(perf)
                model = it.get("model") or it.get("IOClass") or "Apple GPU"
                perf["_name"] = model.decode() if isinstance(model, bytes) else str(model)
                return perf
        return None

    def sample(self) -> dict:
        # ioreg takes ~20 ms; once every 2 s is plenty for the gauge.
        now = time.monotonic()
        if self._last is None or now - self._at >= 2:
            self._last = self._read() or {}
            self._at = now
        p = self._last
        out = {}
        if "Device Utilization %" in p:
            out["gpu"] = int(p["Device Utilization %"])
        return out


# ---- waiting alerts: which app is in front, and bringing one forward ---------------

def frontmost_pid() -> int:
    out = _osascript('tell application "System Events" to get unix id of first process whose frontmost is true')
    return int(out) if out.isdigit() else 0


def focus_pids(pids: list[int]) -> str:
    """Bring forward the app (terminal, VS Code...) that runs the first of `pids` with a window.
    The hook records the Claude Code process and its parents, nearest first."""
    for pid in [int(p) for p in pids]:
        ok = _osascript('tell application "System Events"\n'
                        f'  set ps to every process whose unix id is {pid} and background only is false\n'
                        '  if ps is {} then return "no"\n'
                        '  set frontmost of item 1 of ps to true\n'
                        '  return "ok"\n'
                        'end tell')
        if ok == "ok":
            return f"focused app of pid {pid}"
    return "no window found"
