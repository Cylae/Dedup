"""Read-only discovery of Google Drive for desktop caches and process state."""

import os
import re
import stat
import sys
from pathlib import Path

from . import filesystem as fs

if sys.platform == "win32":
    import winreg

    from .win32 import process_names
else:
    winreg = None

    def process_names() -> list[str]:
        raise OSError("Drive for desktop process discovery requires Windows.")


def _account_caches(root: Path, *, diagnostic: bool) -> list[Path]:
    root = fs.checked(root, missing=True)
    if not root.exists():
        return []
    if not root.is_dir():
        raise NotADirectoryError(str(root))
    if diagnostic and root.name.casefold() == "content_cache":
        return [root]
    found = []
    for item in root.iterdir():
        info = item.lstat()
        if fs.unsafe(info):
            raise ValueError(f"Unsafe DriveFS account entry: {item}")
        if not stat.S_ISDIR(info.st_mode):
            continue
        account = fs.checked(item)
        candidate = fs.checked(account / "content_cache", missing=True)
        if candidate.exists():
            if not candidate.is_dir():
                raise NotADirectoryError(str(candidate))
            found.append(candidate)
    return sorted(found)


def caches(root: Path) -> list[Path]:
    """Diagnose an explicit cache root or an individual content_cache directory."""
    return _account_caches(root, diagnostic=True)


def _root() -> Path:
    if winreg is None:
        raise OSError("Drive for desktop cache discovery requires Windows.")
    for hive, key in (
        (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Policies\Google\DriveFS"),
        (winreg.HKEY_CURRENT_USER, r"SOFTWARE\Google\DriveFS"),
        (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Google\DriveFS"),
    ):
        try:
            with winreg.OpenKey(hive, key, 0, winreg.KEY_READ | winreg.KEY_WOW64_64KEY) as handle:
                value, kind = winreg.QueryValueEx(handle, "ContentCachePath")
        except FileNotFoundError:
            continue
        if (
            kind not in (winreg.REG_SZ, winreg.REG_EXPAND_SZ)
            or not isinstance(value, str)
            or not value.strip()
        ):
            raise ValueError("Invalid DriveFS ContentCachePath registry value.")
        expanded = winreg.ExpandEnvironmentStrings(value.strip())
        if not Path(expanded).is_absolute() or re.search(r"%[^%]+%", expanded):
            raise ValueError("DriveFS ContentCachePath must resolve to an absolute path.")
        return Path(expanded)
    local = os.environ.get("LOCALAPPDATA")
    if not local or not Path(local).is_absolute():
        raise ValueError("Cannot establish the default DriveFS cache path.")
    return Path(local) / "Google" / "DriveFS"


def discover() -> list[Path]:
    """Use only the effective Windows setting. Never promote a diagnostic path."""
    return _account_caches(_root(), diagnostic=False)


def ensure_stopped() -> None:
    """Check all sessions. A failed or empty snapshot cannot establish inactivity."""
    names = process_names()
    if not names or not all(names):
        raise OSError("Cannot confirm whether Drive for desktop is running.")
    if any(name.casefold() == "googledrivefs.exe" for name in names):
        raise ValueError("Confirm all files have synced and quit Drive for desktop before proceeding.")
