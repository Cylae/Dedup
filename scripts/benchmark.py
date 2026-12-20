"""Measure real NTFS inventories. All sparse fixtures stay in a private project workspace."""

import argparse
import ctypes
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))


def generate(path, count):
    import msvcrt
    from ctypes import wintypes as w

    ioctl = ctypes.WinDLL("kernel32", use_last_error=True).DeviceIoControl
    ioctl.argtypes = [w.HANDLE, w.DWORD, w.LPVOID, w.DWORD, w.LPVOID, w.DWORD, w.LPDWORD, w.LPVOID]
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)

    def create(i):
        folder = path / str(i // 1000)
        with open(folder / str(i), "xb", buffering=0) as stream:
            handle = w.HANDLE(msvcrt.get_osfhandle(stream.fileno()))
            returned = w.DWORD()
            if not ioctl(handle, 0x900C4, None, 0, None, 0, ctypes.byref(returned), None):
                raise ctypes.WinError(ctypes.get_last_error())
            # Every full thousand includes a second copy of one small file.
            length = 4096 + (2 * (i // 1000) + 1 if i % 1000 == 999 else i + 1)
            if not kernel.SetFilePointerEx(
                handle, ctypes.c_longlong(length), None, 0
            ) or not kernel.SetEndOfFile(handle):
                raise ctypes.WinError(ctypes.get_last_error())
            if i % 1000 == 0 and kernel.GetCompressedFileSizeW(str(folder / str(i)), None) != 0:
                raise OSError("Sparse fixture allocated data")

    from concurrent.futures import ThreadPoolExecutor

    with ThreadPoolExecutor(12) as pool:
        for start in range(0, count, 1000):
            if shutil.disk_usage(path).free < 5 * 1024**3:
                raise OSError("Insufficient free space for NTFS metadata")
            (path / str(start // 1000)).mkdir()
            end = min(start + 1000, count)
            list(pool.map(create, range(start, end)))
            if end % 100000 == 0:
                print("Created", end, flush=True)
            if end in {101000, count}:
                yield end


def measure(path, count):
    from dedup.scan import Scanner
    from dedup.storage import Policy

    start = time.perf_counter()
    scan = Scanner(path.parent / ".dedup", Policy(0)).run([path])
    elapsed = time.perf_counter() - start
    # PROCESS_MEMORY_COUNTERS (two DWORDs followed by eight SIZE_T values).
    info = (ctypes.c_size_t * 12)()
    if not ctypes.windll.psapi.GetProcessMemoryInfo(
        ctypes.c_void_p(-1), ctypes.byref(info), ctypes.sizeof(info)
    ):
        raise ctypes.WinError()
    peak = info[8 // ctypes.sizeof(ctypes.c_size_t)]
    print(scan.stats, f"{elapsed:.3f}s, peak working set {peak / 2**20:.1f} MiB", flush=True)
    pairs = count // 1000
    expected = {frozenset((str(2 * i), str(i * 1000 + 999))) for i in range(pairs)}
    actual = {frozenset(Path(e.path).name for e in g.entries) for g in scan.groups}
    if (
        scan.stats["indexed"] != count
        or scan.stats["skipped"]
        or actual != expected
        or len(scan.groups) != pairs
        or scan.stats["potential"] != pairs * (4096 + pairs)
    ):
        raise RuntimeError("Benchmark results disagree with the generated corpus")


def main():
    from dedup.storage import mkdir

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=10000)
    parser.add_argument("--measure", type=Path, help=argparse.SUPPRESS)
    options = parser.parse_args()
    if os.name != "nt":
        parser.error("This benchmark requires Windows.")
    if options.measure:
        return measure(options.measure, options.count)
    if not 1 <= options.count <= 1001000:
        parser.error("Choose 1 to 1001000 files.")
    with tempfile.TemporaryDirectory(dir=mkdir(ROOT / ".work"), prefix="bench-") as folder:
        for size in generate(Path(folder), options.count):
            print("Measuring", size, flush=True)
            subprocess.run(
                [sys.executable, "-B", __file__, "--measure", folder, "--count", str(size)], check=True
            )


if __name__ == "__main__":
    main()
