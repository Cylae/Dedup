"""Local filesystem policy and leases. No function follows symbolic links."""

import os
import re
import stat
import sys
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from functools import lru_cache
from io import BufferedReader
from pathlib import Path

if os.name == "nt":
    import winreg

    from . import win32
else:
    import ctypes
    import fcntl
    from threading import local

    _thread = local()


_DOS_DEVICE = re.compile(
    r"(?:con|conin\$|conout\$|aux|prn|nul|com[0-9¹²³]|lpt[0-9¹²³]) *(\.|$)",
    re.I,
)


def unsafe(st: os.stat_result) -> bool:
    """Accept ordinary files and directories, excluding Windows placeholders."""
    return (
        not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode))
        or bool(getattr(st, "st_file_attributes", 0) & (0x400 | 0x1000 | 0x40000 | 0x400000))
        or getattr(st, "st_reparse_tag", 0) & 0xFFFF0FFF == 0x9000001A
    )


def _configured_cloud_roots() -> set[Path]:
    roots: set[Path] = set()
    if os.name != "nt":
        return roots
    for subkey, names in (
        (r"Software\Microsoft\OneDrive\Accounts", ("UserFolder",)),
        (
            r"Software\Google\DriveFS",
            (
                "MountPoint",
                "MountPath",
                "DriveLetter",
                "MountLocation",
                "DefaultMountPoint",
                "DefaultDriveLetter",
            ),
        ),
    ):
        pending = [subkey]
        while pending:
            name = pending.pop()
            try:
                with winreg.OpenKey(winreg.HKEY_CURRENT_USER, name) as key:
                    children, values, _ = winreg.QueryInfoKey(key)
                    pending.extend(name + "\\" + winreg.EnumKey(key, i) for i in range(children))
                    for i in range(values):
                        option, value, _ = winreg.EnumValue(key, i)
                        if option not in names or not isinstance(value, str):
                            continue
                        if re.fullmatch(r"[a-zA-Z]:?\\?", value):
                            value = value[0] + ":\\"
                        if Path(value).is_absolute():
                            roots.add(Path(value))
            except OSError:
                continue
    return roots


@lru_cache(maxsize=4)
def _cloud_prefixes(profile: str | None, *onedrive: str | None, phone_read=False) -> tuple[str, ...]:
    roots = _configured_cloud_roots()
    roots.update(Path(value) for value in onedrive if value)
    if profile:
        if not phone_read:
            roots.add(Path(profile) / "CrossDevice")
        roots.update(
            Path(profile) / folder
            for folder in (
                "Dropbox",
                "iCloudDrive",
                "iCloudPhotos",
                "Google Drive",
                "OneDrive",
            )
        )
    return tuple(os.path.normcase(str(root)).rstrip(os.sep) + os.sep for root in roots)


def _cloud_check(path: Path, *, phone_read=False) -> None:
    prefixes = _cloud_prefixes(
        os.environ.get("USERPROFILE" if os.name == "nt" else "HOME"),
        os.environ.get("OneDrive"),
        os.environ.get("OneDriveCommercial"),
        os.environ.get("OneDriveConsumer"),
        phone_read=phone_read,
    )
    if (os.path.normcase(str(path)) + os.sep).startswith(prefixes):
        raise ValueError(f"Cloud sync location excluded: {path}")


def checked(path: str | Path, *, missing: bool = False, pinned=None, phone_read=False) -> Path:
    """Validate every existing component before descending into it.

    A missing suffix is accepted only for intended outputs. Windows enumeration
    expands short names so a DOS alias cannot defeat path-based protections.
    """
    if not isinstance(path, (str, os.PathLike)):
        raise ValueError("Expected a local path.")
    raw = os.fspath(path)
    if not isinstance(raw, str) or not raw.strip() or "\0" in raw or raw.startswith(("//", "\\\\")):
        raise ValueError(f"Expected a nonempty local path: {raw!r}")
    requested = Path(raw)
    if os.name == "nt":
        if requested.anchor and not re.fullmatch(r"[a-zA-Z]:\\", requested.anchor):
            raise ValueError(f"Expected a fully qualified drive or a relative path: {path}")
        for part in requested.parts[1:] if requested.anchor else requested.parts:
            if part != ".." and (
                re.search(r'[<>:"|?*\x00-\x1f]|[. ]$', part) or _DOS_DEVICE.match(part)
            ):
                raise ValueError(f"Ambiguous Windows name: {part!r}")
    elif ".." in requested.parts:
        raise ValueError("Use a path without parent traversal.")
    full = Path(os.path.abspath(requested))
    if os.name == "nt" and full.drive != full.drive.upper():
        # Normalize the drive too. FindFirstFile supplies canonical components
        # below the root, while SQLite compares path strings byte for byte.
        full = Path(full.drive.upper() + str(full)[len(full.drive) :])
    _cloud_check(full, phone_read=phone_read)
    if os.name == "nt":
        win32.volume(full)
    current = Path(full.anchor)
    parts = full.parts[1:]
    if pinned is not None:
        pinned.check(full)
        current = full.parent
        parts = (full.name,)
    for i, name in enumerate(parts):
        candidate = current / name
        try:
            if os.name == "nt":
                name, attributes = win32.component(candidate)
                directory = bool(attributes & stat.FILE_ATTRIBUTE_DIRECTORY)
            else:
                info = candidate.lstat()
                if unsafe(info):
                    raise ValueError(f"Unsafe path component: {candidate}")
                directory = stat.S_ISDIR(info.st_mode)
        except FileNotFoundError:
            if not missing:
                raise
            current = current.joinpath(*parts[i:])
            break
        current = candidate
        if name != candidate.name:
            current = current.with_name(name)
            _cloud_check(current, phone_read=phone_read)
        if not directory and i + 1 != len(parts):
            raise NotADirectoryError(str(current))
    if current != full:
        _cloud_check(current, phone_read=phone_read)
    return current


def local_drives() -> tuple[list[str], list[str]]:
    """Return one safe root per attached Windows volume and explain skipped letters."""
    if os.name != "nt":
        raise ValueError("Automatic drive discovery requires Windows. Pass local paths instead.")
    volumes: dict[str, str] = {}
    skipped = []
    for letter in sorted(os.listdrives()):
        try:
            root = checked(letter)
            device = win32.device(root)
            if device in volumes:
                skipped.append(f"{letter} is another name for {volumes[device]}")
                continue
            volumes[device] = str(root)
        except (OSError, ValueError) as exc:
            skipped.append(f"{letter} skipped as a local drive ({exc})")
    return list(volumes.values()), skipped


def _info(path: Path) -> os.stat_result:
    info = path.lstat()
    if unsafe(info) or not info.st_ino:
        raise ValueError(f"Expected a safe local file identity: {path}")
    return info


def identity(path: Path) -> str:
    """Python 3.12 exposes Windows file IDs through st_ino, including ReFS IDs."""
    return stat_identity(_info(path))


def stat_identity(info: os.stat_result) -> str:
    if not info.st_ino:
        raise ValueError("Missing file identity")
    return f"{info.st_dev:x}:{info.st_ino:x}"


def change_ns(path: Path) -> int:
    """Change time for cache invalidation. Windows st_ctime is creation time."""
    return win32.change_ns(path) if os.name == "nt" else _info(path).st_ctime_ns


def peers(path: Path, *, phone_read: bool = False) -> tuple[Path, ...]:
    """POSIX has no general name enumeration. Callers must also check st_nlink."""
    path = checked(path, phone_read=phone_read)
    initial = _info(path)
    if initial.st_nlink == 1 or os.name != "nt":
        return (path,)
    names = {checked(p, phone_read=phone_read) for p in win32.names(path)}
    if path not in names or len(names) != initial.st_nlink:
        raise ValueError(f"Incomplete hardlink enumeration: {path}")
    for name in names:
        current = _info(name)
        if not os.path.samestat(initial, current) or current.st_nlink != len(names):
            raise ValueError(f"Hardlinks changed during enumeration: {path}")
    return tuple(sorted(names))


def _single_stream(path: Path) -> bool:
    if os.name == "nt":
        return not win32.has_streams(path)
    return not hasattr(os, "listxattr") or not os.listxattr(path, follow_symlinks=False)


def _plain(path: Path, info: os.stat_result) -> bool:
    return stat.S_ISREG(info.st_mode) and os.access(path, os.R_OK) and _single_stream(path)


def plain(path: Path) -> bool:
    """Test whether a file has only its ordinary data stream."""
    try:
        path = checked(path)
        return _plain(path, _info(path))
    except (OSError, ValueError):
        return False


def plain_directory(path: Path) -> bool:
    """Directory streams would be lost by an ordinary recursive copy."""
    try:
        path = checked(path)
        return stat.S_ISDIR(_info(path).st_mode) and _single_stream(path)
    except (OSError, ValueError):
        return False


def link_profile(path: Path, *, pinned=None):
    """Collect link constraints once per file in a comparison batch."""
    try:
        path = checked(path, pinned=pinned)
        info = _info(path)
        if info.st_nlink >= 1023 or not _plain(path, info):
            return None
        if os.name == "nt":
            if info.st_file_attributes & ~0xA0 or win32.volume(path) != "NTFS":
                return None
            return info, (info.st_dev, path.drive.lower(), win32.security(path))
        return info, (info.st_dev, info.st_uid, info.st_gid, info.st_mode)
    except (OSError, ValueError):
        return None


def compatible(first, second) -> bool:
    return (
        first is not None
        and second is not None
        and first[1] == second[1]
        and first[0].st_ino != second[0].st_ino
        and second[0].st_nlink == 1
    )


def linkable(a: Path, b: Path) -> bool:
    """Live operations always refresh both endpoints."""
    return compatible(link_profile(a), link_profile(b))


@contextmanager
def scan_parents(names, *, phone_read: bool = False):
    """Reuse a canonical Windows directory only while its entire ancestry is held."""
    with ExitStack() as stack:
        pinned = None
        if os.name == "nt" and len(names) >= 4:
            path = Path(names[0])
            parent = str(path.parent)
            if all(os.path.dirname(name) == parent for name in names):
                try:
                    if str(checked(path.parent, phone_read=phone_read)) == parent:
                        candidate = stack.enter_context(win32.pin(path))
                        if str(checked(path.parent, phone_read=phone_read)) == parent:
                            candidate.check(path)
                            pinned = candidate
                except (OSError, ValueError):
                    # Preserve per-file diagnostics when a directory cannot be held.
                    stack.close()
        yield pinned


@contextmanager
def lease(
    path: Path, *, movable: bool = False, pinned=None, phone_read=False
) -> Iterator[BufferedReader]:
    """Deny concurrent writes on Windows. POSIX locks are advisory."""
    path = checked(path, pinned=pinned, phone_read=phone_read and not movable)
    if not stat.S_ISREG(_info(path).st_mode):
        raise ValueError(f"Expected an ordinary file: {path}")
    if sys.platform == "win32":
        with win32.reader(path, movable=movable, pinned=pinned) as stream:
            yield stream
        return
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
        if not os.path.samestat(os.fstat(stream.fileno()), _info(path)):
            raise ValueError(f"File changed while opening: {path}")
        if not hasattr(_thread, "moves"):
            _thread.moves = {}
        if movable:
            _thread.moves[stream] = (path, path)
        try:
            yield stream
        finally:
            _thread.moves.pop(stream, None)


def rename(source: Path, dest: Path) -> None:
    """Move without replacing existing files or falling back to a copy."""
    source, dest = checked(source), checked(dest, missing=True)
    if dest.exists():
        raise FileExistsError(str(dest))
    if os.name == "nt":
        win32.rename(source, dest)
        return
    # A check-then-os.rename on POSIX would overwrite a racing destination.
    libc = ctypes.CDLL(None, use_errno=True)
    if not hasattr(libc, "renameat2"):
        raise OSError("This platform does not provide renameat2 with RENAME_NOREPLACE.")
    moves = getattr(_thread, "moves", {})
    for stream, (_, current) in moves.items():
        if source == current and not os.path.samestat(os.fstat(stream.fileno()), _info(source)):
            raise ValueError(f"Leased file has been replaced: {source}")
    if libc.renameat2(-100, os.fsencode(source), -100, os.fsencode(dest), 1):
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(dest))
    for stream, (original, current) in moves.items():
        if current == source:
            moves[stream] = (original, dest)


def discard(path: Path) -> None:
    """Unlink a single staged backup inside its active movable lease."""
    path = checked(path)
    if os.name == "nt":
        win32.discard(path)
        return
    for stream, (original, current) in getattr(_thread, "moves", {}).items():
        if (
            path == current
            and original != current
            and plain(path)
            and path.stat().st_nlink == 1
            and os.path.samestat(os.fstat(stream.fileno()), _info(path))
        ):
            path.unlink()
            return
    raise ValueError(f"No matching single-link staged file lease for {path}")


@contextmanager
def writer_lock(directory: Path) -> Iterator[None]:
    """Acquire a nonblocking writer lock. Never truncate or unlink the marker."""
    path = checked(checked(directory) / "writer.lock", missing=True)
    if sys.platform == "win32":
        manager = win32.reader(path, lock=True)
    else:
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        manager = os.fdopen(fd, "r+b")
    with manager as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(f"Invalid writer lock: {path}")
        if sys.platform != "win32":
            fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
