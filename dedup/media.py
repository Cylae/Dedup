"""Choose conservative read parallelism from Windows volume properties."""

import os

AUTO_LIMIT = 8
MANUAL_JOBS = range(1, 5)


def _properties(drive):
    import ctypes as c
    from ctypes.wintypes import DWORD, HANDLE, LPVOID

    from . import win32

    query = win32._bind(
        "DeviceIoControl", c.c_int, HANDLE, DWORD, LPVOID, DWORD, LPVOID, DWORD, c.POINTER(DWORD), LPVOID
    )
    handle = win32._open("\\\\.\\" + drive, 0, 7, None, 3, 0, None)
    if handle == win32._INVALID:
        raise c.WinError(c.get_last_error())
    try:

        def read(prop):
            request = (DWORD * 3)(prop, 0, 0)
            response = c.create_string_buffer(4096)
            used = DWORD()
            if not query(
                handle,
                0x2D1400,
                request,
                c.sizeof(request),
                response,
                len(response),
                c.byref(used),
                None,
            ):
                return b""
            return response.raw[: used.value]

        descriptor = read(0)
        penalty = read(7)
        bus = int.from_bytes(descriptor[28:32], "little")
        seek = penalty[8] if len(penalty) >= 9 else None
        return bus, seek
    finally:
        win32._close(handle)


def concurrency(drive: str) -> int:
    if os.name != "nt" or not drive:
        return 1
    try:
        bus, seek = _properties(drive)
    except OSError:
        return 1
    if seek == 1:
        return 1
    if bus == 17:  # BusTypeNvme
        return 4
    return 2 if seek == 0 else 1


def reader_limit(volume: str, limits: dict[str, int]) -> int:
    """Probe each volume at most once per scan, independently of the others."""
    if volume not in limits:
        limits[volume] = concurrency(volume)
    return limits[volume]
