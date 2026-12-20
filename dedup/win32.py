"""Windows storage primitives used by filesystem.py. Requires only Python's CRT."""

import ctypes as c
import msvcrt
import os
import re
from contextlib import ExitStack, contextmanager
from ctypes.wintypes import BOOL, DWORD, HANDLE, LPCWSTR, LPVOID, LPWSTR, WIN32_FIND_DATAW
from pathlib import Path
from threading import local


class BasicInfo(c.Structure):
    _fields_ = [
        ("created", c.c_longlong),
        ("accessed", c.c_longlong),
        ("written", c.c_longlong),
        ("changed", c.c_longlong),
        ("attributes", DWORD),
    ]


class Stream(c.Structure):
    _fields_ = [("size", c.c_longlong), ("name", c.c_wchar * 296)]


class RenameInfo(c.Structure):
    _fields_ = [
        ("replace", DWORD),
        ("directory", HANDLE),
        ("length", DWORD),
        ("name", c.c_wchar * 1),
    ]


_kernel = c.WinDLL("kernel32", use_last_error=True)
_security = c.WinDLL("advapi32", use_last_error=True)
_INVALID = HANDLE(-1).value
_EOF = 38
_DIRECTORY = 0x10
_READ = 0x80000000
_DELETE = 0x10000
_OPEN_EXISTING = 3
_OPEN_ALWAYS = 4
_OPEN_REPARSE = 0x00200000
_BACKUP_SEMANTICS = 0x02000000
_SEQUENTIAL = 0x08000000
# Reparse point, offline, recall on open, recall on data access.
UNSAFE = 0x400 | 0x1000 | 0x40000 | 0x400000


def _bind(name, result, *args, dll=_kernel):
    function = getattr(dll, name)
    function.restype = result
    function.argtypes = args
    return function


_open = _bind("CreateFileW", HANDLE, LPCWSTR, DWORD, DWORD, LPVOID, DWORD, DWORD, HANDLE)
_close = _bind("CloseHandle", BOOL, HANDLE)
_get = _bind("GetFileInformationByHandleEx", BOOL, HANDLE, c.c_int, LPVOID, DWORD)
_set = _bind("SetFileInformationByHandle", BOOL, HANDLE, c.c_int, LPVOID, DWORD)
_find = _bind("FindFirstFileW", HANDLE, LPCWSTR, c.POINTER(WIN32_FIND_DATAW))
_end = _bind("FindClose", BOOL, HANDLE)
_first_name = _bind("FindFirstFileNameW", HANDLE, LPCWSTR, DWORD, c.POINTER(DWORD), LPWSTR)
_next_name = _bind("FindNextFileNameW", BOOL, HANDLE, c.POINTER(DWORD), LPWSTR)
_first_stream = _bind("FindFirstStreamW", HANDLE, LPCWSTR, c.c_int, c.POINTER(Stream), DWORD)
_next_stream = _bind("FindNextStreamW", BOOL, HANDLE, c.POINTER(Stream))
_device = _bind("QueryDosDeviceW", DWORD, LPCWSTR, LPWSTR, DWORD)
_type = _bind("GetDriveTypeW", DWORD, LPCWSTR)
_volume = _bind(
    "GetVolumeInformationW",
    BOOL,
    LPCWSTR,
    LPWSTR,
    DWORD,
    LPVOID,
    LPVOID,
    LPVOID,
    LPWSTR,
    DWORD,
)
_descriptor = _bind(
    "GetFileSecurityW",
    BOOL,
    LPCWSTR,
    DWORD,
    LPVOID,
    DWORD,
    c.POINTER(DWORD),
    dll=_security,
)


def _native(path: Path) -> str:
    return "\\\\?\\" + str(path)


def _error(path: Path) -> OSError:
    err = c.WinError(c.get_last_error())
    err.filename = str(path)
    return err


def device(path: Path) -> str:
    target = c.create_unicode_buffer(32768)
    if not _device(path.drive, target, len(target)):
        raise _error(path)
    if not re.fullmatch(r"\\Device\\HarddiskVolume\d+", target.value, re.I) or _type(
        path.anchor
    ) not in (2, 3):
        raise ValueError(f"Expected a directly attached volume: {path.drive}")
    return target.value


def volume(path: Path) -> str:
    """Accept drive letters backed by actual local disks. Reject SUBST and network mappings."""
    device(path)
    label, fs = c.create_unicode_buffer(261), c.create_unicode_buffer(261)
    if not _volume(path.anchor, label, len(label), None, None, None, fs, len(fs)):
        raise _error(path)
    if label.value.casefold() in {
        "google drive",
        "drive file stream",
        "google drivefs",
        "dropbox",
        "icloud drive",
        "onedrive",
    }:
        raise ValueError(f"Cloud volume excluded: {path.drive}")
    return fs.value


def component(path: Path) -> tuple[str, int]:
    """Read the long spelling and placeholder attributes without opening the file."""
    data = WIN32_FIND_DATAW()
    search = _find(_native(path), c.byref(data))
    if search == _INVALID:
        raise _error(path)
    _end(search)
    if data.dwFileAttributes & UNSAFE or data.dwReserved0 & 0xFFFF0FFF == 0x9000001A:
        raise ValueError(f"Reparse point or cloud placeholder: {path}")
    return data.cFileName, data.dwFileAttributes


def names(path: Path) -> list[Path]:
    buffer = c.create_unicode_buffer(32768)
    length = DWORD(len(buffer))
    search = _first_name(_native(path), 0, c.byref(length), buffer)
    if search == _INVALID:
        raise _error(path)
    try:
        results = []
        while True:
            results.append(Path(path.anchor) / buffer.value.lstrip("\\"))
            length.value = len(buffer)
            if not _next_name(search, c.byref(length), buffer):
                if c.get_last_error() == _EOF:
                    return results
                raise _error(path)
    finally:
        _end(search)


def has_streams(path: Path) -> bool:
    data = Stream()
    search = _first_stream(_native(path), 0, c.byref(data), 0)
    if search == _INVALID:
        if c.get_last_error() == _EOF:
            return False
        raise _error(path)
    try:
        while data.name == "::$DATA":
            if not _next_stream(search, c.byref(data)):
                if c.get_last_error() == _EOF:
                    return False
                raise _error(path)
        return True
    finally:
        _end(search)


def security(path: Path) -> bytes:
    """Self-relative owner, primary group and discretionary ACL."""
    required = DWORD()
    _descriptor(_native(path), 7, None, 0, c.byref(required))
    if c.get_last_error() != 122:  # ERROR_INSUFFICIENT_BUFFER
        raise _error(path)
    data = c.create_string_buffer(required.value)
    if not _descriptor(_native(path), 7, data, len(data), c.byref(required)):
        raise _error(path)
    return data.raw[: required.value]


def _basic(handle: int, path: Path) -> BasicInfo:
    info = BasicInfo()
    if not _get(handle, 0, c.byref(info), c.sizeof(info)):
        raise _error(path)
    return info


def change_ns(path: Path) -> int:
    if volume(path) != "NTFS":
        return 0
    handle = _open(_native(path), 0x80, 7, None, _OPEN_EXISTING, _OPEN_REPARSE, None)
    if handle == _INVALID:
        raise _error(path)
    try:
        # Windows FILETIME counts 100-nanosecond units since 1601.
        return max(0, (_basic(handle, path).changed - 116444736000000000) * 100)
    finally:
        _close(handle)


@contextmanager
def _parents(path: Path):
    """Hold each ancestor without FILE_SHARE_DELETE while a name is in use."""
    with ExitStack() as stack:
        handles = []
        for parent in reversed(path.parents):
            if not parent.name:
                continue
            handle = _open(
                _native(parent),
                0xA0,
                3,
                None,
                _OPEN_EXISTING,
                _OPEN_REPARSE | _BACKUP_SEMANTICS,
                None,
            )
            if handle == _INVALID:
                raise _error(parent)
            stack.callback(_close, handle)
            if _basic(handle, parent).attributes & (UNSAFE | _DIRECTORY) != _DIRECTORY:
                raise ValueError(f"Unsafe directory: {parent}")
            handles.append((parent, handle))
        yield handles


class PinnedParents:
    """A short-lived set of directory handles owned by one scan worker."""

    def __init__(self, path, handles, disk):
        self.parent = str(path.parent)
        self.handles = handles
        self.disk = disk

    def check(self, path):
        if self.handles is None or self.parent != str(path.parent) or device(path) != self.disk:
            raise ValueError(f"Directory or device changed: {path}")
        for parent, handle in self.handles:
            if _basic(handle, parent).attributes & (UNSAFE | _DIRECTORY) != _DIRECTORY:
                raise ValueError(f"Unsafe directory: {parent}")


@contextmanager
def pin(path):
    disk = device(path)
    with _parents(path) as handles:
        pinned = PinnedParents(path, handles, disk)
        try:
            yield pinned
        finally:
            pinned.handles = None


# A movable lease requests DELETE access itself. It denies other opens for
# delete, so a verified name can only move through its existing handle here.
_thread = local()


@contextmanager
def reader(path: Path, *, movable=False, lock=False, pinned=None):
    access = _READ | (_DELETE if movable else 0)
    with ExitStack() as stack:
        if pinned is None or movable or lock:
            stack.enter_context(_parents(path))
        else:
            pinned.check(path)
        handle = _open(
            _native(path),
            access,
            0 if lock else 1,
            None,
            _OPEN_ALWAYS if lock else _OPEN_EXISTING,
            _OPEN_REPARSE | _SEQUENTIAL,
            None,
        )
        if handle == _INVALID:
            raise _error(path)
        try:
            if _basic(handle, path).attributes & (UNSAFE | _DIRECTORY):
                raise ValueError(f"Unsafe file: {path}")
            fd = msvcrt.open_osfhandle(handle, os.O_RDONLY | os.O_BINARY)
        except BaseException:
            _close(handle)
            raise
        # Ownership of the native handle has transferred to the file descriptor.
        with os.fdopen(fd, "rb") as stream:
            if not movable:
                yield stream
                return
            if not hasattr(_thread, "moves"):
                _thread.moves = {}
            _thread.moves[handle] = (path, path)
            try:
                yield stream
            finally:
                _thread.moves.pop(handle, None)


def rename(source: Path, destination: Path) -> None:
    with _parents(source), _parents(destination):
        for handle, (original, path) in getattr(_thread, "moves", {}).items():
            if source == path:
                encoded = _native(destination).encode("utf-16-le")
                size = RenameInfo.name.offset + len(encoded) + 2
                data = c.create_string_buffer(size)
                RenameInfo.from_buffer(data).length = len(encoded)
                c.memmove(c.addressof(data) + RenameInfo.name.offset, encoded, len(encoded))
                if not _set(handle, 3, data, size):  # FileRenameInfo, ReplaceIfExists = false
                    raise _error(destination)
                _thread.moves[handle] = (original, destination)
                return
        # On Windows os.rename never replaces an existing destination.
        os.rename(source, destination)


def discard(path: Path) -> None:
    for handle, (original, current) in getattr(_thread, "moves", {}).items():
        if path == current and current != original:
            if path.stat().st_nlink != 1 or has_streams(path):
                raise ValueError(f"Staged file acquired a link or named stream: {path}")
            # FileDispositionInfoEx, DELETE | POSIX_SEMANTICS. Address only the
            # original handle and never clear protective attributes.
            flags = DWORD(3)
            if not _set(handle, 21, c.byref(flags), c.sizeof(flags)):
                raise _error(path)
            del _thread.moves[handle]
            return
    raise ValueError(f"No staged file lease for {path}")


class _ProcessEntry(c.Structure):
    _fields_ = [
        ("size", DWORD),
        ("usage", DWORD),
        ("pid", DWORD),
        ("heap", c.c_size_t),
        ("module", DWORD),
        ("threads", DWORD),
        ("parent", DWORD),
        ("priority", c.c_long),
        ("flags", DWORD),
        ("name", c.c_wchar * 260),
    ]


_snapshot = _bind("CreateToolhelp32Snapshot", HANDLE, DWORD, DWORD)
_first_process = _bind("Process32FirstW", BOOL, HANDLE, c.POINTER(_ProcessEntry))
_next_process = _bind("Process32NextW", BOOL, HANDLE, c.POINTER(_ProcessEntry))


def process_names() -> list[str]:
    """Snapshot image names across sessions without opening or controlling processes."""
    snapshot = _snapshot(2, 0)  # TH32CS_SNAPPROCESS
    if snapshot == _INVALID:
        raise c.WinError(c.get_last_error())
    try:
        entry = _ProcessEntry()
        entry.size = c.sizeof(entry)
        if not _first_process(snapshot, c.byref(entry)):
            raise c.WinError(c.get_last_error())
        result = [entry.name]
        while _next_process(snapshot, c.byref(entry)):
            result.append(entry.name)
        if c.get_last_error() != 18:  # ERROR_NO_MORE_FILES
            raise c.WinError(c.get_last_error())
        return result
    finally:
        _close(snapshot)
