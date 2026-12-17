"""Start the companion when you sign in to Windows or macOS, hidden (no console window).

    uv run deskhub-install            # add the login shortcut
    uv run deskhub-install --remove   # take it away again

On Windows it puts a shortcut in your Startup folder that runs the companion with
pythonw, so no terminal window opens. On macOS it adds a LaunchAgent
(~/Library/LaunchAgents/com.deskhub.companion.plist). Either way its log goes to
~/.deskhub/companion.log.
"""
import argparse
import os
import pathlib
import subprocess
import sys

from .appdirs import FROZEN, app_dir, default_config, hidden_python

COMPANION_DIR = app_dir()
LINK_NAME = "Desk Hub companion.lnk"
MAC_LABEL = "com.deskhub.companion"
MAC = sys.platform == "darwin"


def startup_dir() -> pathlib.Path:
    return pathlib.Path(os.environ.get("APPDATA", pathlib.Path.home() / "AppData/Roaming")) \
        / "Microsoft/Windows/Start Menu/Programs/Startup"


def link_path() -> pathlib.Path:
    if MAC:
        return pathlib.Path.home() / "Library/LaunchAgents" / f"{MAC_LABEL}.plist"
    return startup_dir() / LINK_NAME


def mac_install(config: pathlib.Path) -> pathlib.Path:
    """A LaunchAgent that starts the companion at login (and again if it crashes)."""
    import plistlib

    plist = link_path()
    plist.parent.mkdir(parents=True, exist_ok=True)
    log_dir = pathlib.Path.home() / ".deskhub"
    log_dir.mkdir(exist_ok=True)
    python = pathlib.Path(sys.executable)
    data = {
        "Label": MAC_LABEL,
        "ProgramArguments": [str(python), "-m", "deskhub", "--tray", "--config", str(config),
                             "--log", str(log_dir / "companion.log")],
        "WorkingDirectory": str(COMPANION_DIR),
        "RunAtLoad": True,
        # Crashes start it again; a normal exit (Quit, or a restart that started its own
        # replacement) does not.
        "KeepAlive": {"SuccessfulExit": False},
        "AbandonProcessGroup": True,
        "ProcessType": "Interactive",
        "StandardErrorPath": str(log_dir / "companion.err.log"),
        "EnvironmentVariables": {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"},
    }
    uid = str(os.getuid())
    subprocess.run(["launchctl", "bootout", f"gui/{uid}/{MAC_LABEL}"], capture_output=True)
    with open(plist, "wb") as f:
        plistlib.dump(data, f)
    subprocess.run(["launchctl", "bootstrap", f"gui/{uid}", str(plist)], capture_output=True)
    return plist


def pythonw() -> pathlib.Path:
    """pythonw.exe next to the Python running this (the project's .venv under uv), or deskhub.exe."""
    return hidden_python()


def command(frozen: bool = FROZEN) -> str:
    """How to run this tool again: the release has no uv, only deskhub-cli.exe."""
    return "deskhub-cli startup" if frozen else "uv run deskhub-startup"


def installed() -> bool:
    return link_path().is_file()


def install(config: pathlib.Path | None = None) -> pathlib.Path:
    """Create (or refresh) the Startup shortcut. Returns its path."""
    config = (config or default_config()).resolve()
    if MAC:
        return mac_install(config)
    link = link_path()
    link.parent.mkdir(parents=True, exist_ok=True)
    # Paths travel in environment variables, so no quoting games in the script.
    env = {**os.environ, "DH_LINK": str(link), "DH_EXE": str(pythonw()),
           "DH_ARGS": ("" if FROZEN else "-m deskhub ") + f'--tray --config "{config}"', "DH_DIR": str(COMPANION_DIR)}
    script = ("$s = (New-Object -ComObject WScript.Shell).CreateShortcut($env:DH_LINK); "
              "$s.TargetPath = $env:DH_EXE; $s.Arguments = $env:DH_ARGS; "
              "$s.WorkingDirectory = $env:DH_DIR; $s.Description = 'Desk Hub companion'; "
              "$s.WindowStyle = 7; $s.Save()")
    subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", script],
                   env=env, check=True, capture_output=True)
    return link


def remove() -> bool:
    """Delete the shortcut. Returns whether there was one."""
    link = link_path()
    if link.is_file():
        if MAC:
            subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{MAC_LABEL}"], capture_output=True)
        link.unlink()
        return True
    return False


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--remove", action="store_true", help="stop starting with Windows")
    ap.add_argument("--config", help="config.toml to use (default: the companion's)")
    args = ap.parse_args()
    if args.remove:
        print("Removed: the companion no longer starts when you sign in." if remove()
              else "The companion wasn't set to start when you sign in.")
        return
    if not MAC and not pythonw().is_file():
        sys.exit(f"{pythonw()} is missing. Install Desk Hub again." if FROZEN else
                 f"pythonw.exe not found at {pythonw()}. Run `uv sync` in {COMPANION_DIR} first.")
    link = install(pathlib.Path(args.config) if args.config else None)
    print(f"Done: the companion starts hidden when you sign in ({link}).\n"
          f"Its log is ~/.deskhub/companion.log. To undo: {command()} --remove")


if __name__ == "__main__":
    main()
