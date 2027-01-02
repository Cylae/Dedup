"""Measure NTFS scans or offline Drive reviews in a private project workspace."""

import argparse
import base64
import csv
import ctypes
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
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


def peak_mib():
    # PROCESS_MEMORY_COUNTERS (two DWORDs followed by eight SIZE_T values).
    info = (ctypes.c_size_t * 12)()
    if not ctypes.windll.psapi.GetProcessMemoryInfo(
        ctypes.c_void_p(-1), ctypes.byref(info), ctypes.sizeof(info)
    ):
        raise ctypes.WinError()
    return info[8 // ctypes.sizeof(ctypes.c_size_t)] / 2**20


def measure(path, count):
    from dedup.scan import Scanner
    from dedup.storage import Policy

    start = time.perf_counter()
    scan = Scanner(path.parent / ".dedup", Policy(0)).run([path])
    elapsed = time.perf_counter() - start
    print(scan.stats, f"{elapsed:.3f}s, peak working set {peak_mib():.1f} MiB", flush=True)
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


def listing(count, workload):
    """Stream rclone-style JSON. The last file of each full block matches its first."""
    yield "["
    for i in range(count):
        body = i - 49 if i % 50 == 49 else i
        digest = hashlib.sha256(str(body).encode()).hexdigest()
        size = 4096 + body if workload == "unique" else 4096
        comma = "," if i + 1 < count else ""
        yield (
            f'{{"ID":"id-{i}","Path":"item-{i:07}.bin","Size":{size},"IsDir":false,'
            f'"ModTime":"2026-01-01T00:00:00Z","Hashes":{{"SHA-256":"{digest}"}}}}{comma}'
        )
    yield "]"


def html_pairs(path):
    page = path.read_text(encoding="utf-8")
    meta = json.loads(page.split('id="scan">', 1)[1].split("</script>", 1)[0])
    groups = meta["groups"]
    for chunk in re.findall(r'class="part">([^<]+)</script>', page):
        groups.extend(json.loads(gzip.decompress(base64.b64decode(chunk))))
    for group in groups:
        keep, target = group["entries"]
        if keep["decision"] != "keep":
            raise RuntimeError("Missing HTML survivor")
        yield keep["path"], target["path"], target["decision"], target["size"]


def verify_review(folder, count, workload, scan, data):
    expected = []
    for i in range(0, count - 49, 50):
        size = 4096 + i if workload == "unique" else 4096
        expected.append((f"fixture:item-{i:07}.bin", f"fixture:item-{i + 49:07}.bin", "trash", size))

    def check(label, pairs):
        if sorted(pairs) != expected:
            raise RuntimeError(f"{label} disagrees with the generated pairs")

    if scan.stats["indexed"] != count or scan.stats["skipped"]:
        raise RuntimeError("Incomplete Drive inventory")
    pairs = sorted(tuple(e.path for e in group.entries) for group in scan.groups)
    if pairs != [row[:2] for row in expected] or scan.stats["potential"] != sum(r[3] for r in expected):
        raise RuntimeError("Unexpected duplicate groups")
    if expected:
        totals = next(r for r in data["comparison"] if r["strategy"] == "drive-duplicates")
        if totals["trash"] != len(expected) or totals["bytes"] != scan.stats["potential"]:
            raise RuntimeError("Unexpected comparison totals")
    saved = json.loads((folder / "plan.json").read_bytes())
    check(
        "Plan",
        (
            (r["survivor"]["path"], r["target"]["path"], r["action"], r["target"]["size"])
            for r in saved["actions"]
        ),
    )
    with (folder / "actions.csv").open(encoding="utf-8", newline="") as stream:
        check(
            "CSV",
            ((r["keep"], r["target"], r["action"], int(r["bytes"])) for r in csv.DictReader(stream)),
        )
    check("HTML", html_pairs(folder / "report.html"))
    return len(expected)


def measure_review(folder, count, workload):
    from dedup import plan, reports
    from dedup.drive import Drive
    from dedup.scan import Scanner, recheck_duplicates
    from dedup.storage import Policy, encode, publish

    class OfflineDrive(Drive):
        @contextmanager
        def _run(self, command, *args):
            if command == "listremotes":
                yield io.StringIO('[{"name":"fixture","type":"drive"}]')
            elif command == "lsjson":
                yield listing(count, workload)
            else:
                raise RuntimeError("Only offline inventory is available")

    stages = {}

    @contextmanager
    def stage(name):
        start = time.perf_counter()
        yield
        stages[name] = dict(seconds=round(time.perf_counter() - start, 4), peak_mib=round(peak_mib(), 2))

    state, policy = folder / ".dedup", Policy(0)
    with stage("scan"):
        scan = Scanner(state, policy).run([], client=OfflineDrive(), remote="fixture:")
    with stage("plan"):
        recheck_duplicates(scan, policy.keep)
        data = reports.summary(scan, "one-click", allow_peers=False, comparison=True)
        doc, rows = plan.document(
            state, [], "fixture:", policy, False, "drive-duplicates", False, None, scan
        )
        data.update(plan=doc, impact=plan.impact(rows))
        del rows
    with stage("export"):
        content = encode(doc)
        data.update(approval=hashlib.sha256(content).hexdigest(), file=str(folder / "plan.json"))
        publish(folder / "plan.json", content)
        del content
        outputs = [folder / "report.html", folder / "actions.csv"]
        data["reports"] = list(map(str, outputs))
        for output in outputs:
            reports.export(output, data)
    verified = verify_review(folder, count, workload, scan, data)
    print(json.dumps(dict(workload=workload, records=count, verified_actions=verified, stages=stages)))


def main():
    from dedup.storage import mkdir

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--count", type=int, default=10000)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--measure", type=Path, help=argparse.SUPPRESS)
    mode.add_argument("--review", action="store_true", help="Compare two offline Drive workloads")
    mode.add_argument("--workload", choices=("unique", "same"), help=argparse.SUPPRESS)
    options = parser.parse_args()
    if os.name != "nt":
        parser.error("This benchmark requires Windows.")
    if not 1 <= options.count <= 1001000:
        parser.error("Choose 1 to 1001000 files.")
    if options.measure:
        return measure(options.measure, options.count)
    if options.review:
        for workload in ("unique", "same"):
            subprocess.run(
                [sys.executable, "-B", __file__, "--workload", workload, "--count", str(options.count)],
                check=True,
            )
        return
    with tempfile.TemporaryDirectory(dir=mkdir(ROOT / ".work"), prefix="bench-") as folder:
        if options.workload:
            return measure_review(Path(folder), options.count, options.workload)
        for size in generate(Path(folder), options.count):
            print("Measuring", size, flush=True)
            subprocess.run(
                [sys.executable, "-B", __file__, "--measure", folder, "--count", str(size)], check=True
            )


if __name__ == "__main__":
    main()
