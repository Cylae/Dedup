"""Google Drive metadata and single-file Trash operations through rclone."""

import json
import os
import re
import subprocess
import threading
import time
from collections import Counter
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import IO

from .diagnostics import TRACE, log
from .filesystem import checked
from .model import Entry

CHECKERS = range(1, 17)
TPS = range(1, 21)
DEFAULT_CHECKERS = 8
DEFAULT_TPS = 8

_HASHES = ("--hash", "--hash-type", "SHA-256", "--hash-type", "MD5")
_OPTIONS = ("--drive-skip-shortcuts=true", "--drive-skip-gdocs=true", "--drive-trashed-only=false")
_CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\ud800-\udfff]")
_TIME = re.compile(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,9}))?(Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)")
_EPOCH = datetime(1970, 1, 1, tzinfo=UTC)


def normalize(remote: str) -> str:
    """Accept a named remote only. Connection parameters are internal."""
    if not isinstance(remote, str):
        raise ValueError("Expected a named rclone remote.")
    name, colon, path = remote.partition(":")
    if not colon or not re.fullmatch(r"[\w.+@][\w.+@ -]*[\w.+@-]", name):
        raise ValueError("Use a named Drive remote such as gdrive:Photos.")
    path = path.replace("\\", "/")
    if _CONTROL.search(path) or "//" in path or any(p in (".", "..") for p in path.split("/")):
        raise ValueError("Ambiguous Drive path.")
    return f"{name}:{path.strip('/')}"


def within(path: str, root: str) -> bool:
    """Conservatively match profile aliases while preserving Drive filename case."""
    name, relative = normalize(path).split(":", 1)
    profile, prefix = normalize(root).split(":", 1)
    return name.casefold() == profile.casefold() and (
        not prefix or relative == prefix or relative.startswith(prefix + "/")
    )


def _connection(path: str) -> str:
    name, relative = path.split(":", 1)
    return f"{name},type=drive,use_trash=true:{relative}"


def _command(exclude: tuple[Path, ...] = ()) -> tuple[str, ...]:
    # On Windows a generic executable search may prefer the current directory.
    for segment in os.get_exec_path():
        directory = Path(segment.strip('"'))
        if directory.is_absolute():
            try:
                candidate = directory / ("rclone.exe" if os.name == "nt" else "rclone")
                if any(candidate.is_relative_to(root) for root in exclude):
                    continue
                program = checked(candidate)
                if any(program.is_relative_to(root) for root in exclude):
                    continue
                if program.is_file() and os.access(program, os.X_OK):
                    return (str(program),)
            except (OSError, ValueError):
                continue
    raise OSError("Install rclone on a trusted local PATH to use Google Drive.")


def _unique(pairs: list[tuple]) -> dict:
    result = dict(pairs)
    if len({key.casefold() for key in result}) != len(pairs):
        raise ValueError("Duplicate field in rclone response.")
    return result


def _rows(stream: IO[str]) -> Iterator[dict]:
    """Consume rclone's one-object-per-line JSON array without buffering it."""
    lines = (line.strip() for line in stream if line.strip())
    first = next(lines, None)
    if first != "[":
        if not first or next(lines, None) is not None:
            raise ValueError("Expected an rclone listing.")
        rows = json.loads(first, object_pairs_hook=_unique)
        if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
            raise ValueError("Malformed rclone listing.")
        yield from rows
        return
    state = "first"
    for line in lines:
        if line == "]" and state != "more":
            break
        if state == "last":
            raise ValueError("Missing separator in rclone listing.")
        state = "more" if line.endswith(",") else "last"
        item = json.loads(line.removesuffix(","), object_pairs_hook=_unique)
        if not isinstance(item, dict):
            raise ValueError("Malformed Drive metadata.")
        yield item
    else:
        raise ValueError("Incomplete rclone listing.")
    if next(lines, None) is not None:
        raise ValueError("Trailing data in rclone listing.")


def _modified(value: str) -> int:
    match = _TIME.fullmatch(value)
    if not match:
        raise ValueError("Expected an RFC 3339 timestamp.")
    seconds, fraction, zone = match.groups()
    delta = datetime.fromisoformat(seconds + zone) - _EPOCH
    return (delta.days * 86400 + delta.seconds) * 10**9 + int((fraction or "").ljust(9, "0"))


def _entry(path: str, row: dict) -> Entry:
    size, object_id = row["Size"], row["ID"]
    if row["IsDir"] is not False or row.get("OrigID") or type(size) is not int or not 0 <= size < 2**63:
        raise ValueError("Expected a regular Drive file.")
    if not isinstance(object_id, str) or not object_id.strip() or _CONTROL.search(object_id):
        raise ValueError("Missing or ambiguous Drive ID.")
    hashes = row["Hashes"]
    if not isinstance(hashes, dict):
        raise ValueError("Missing Drive hashes.")
    digests = {}
    for key, value in hashes.items():
        algorithm = key.lower().replace("-", "")
        if algorithm not in ("sha256", "md5"):
            continue
        length = 64 if algorithm == "sha256" else 32
        if algorithm in digests or len(value) != length or not re.fullmatch("[a-fA-F0-9]+", value):
            raise ValueError("Invalid or repeated Drive checksum.")
        digests[algorithm] = value.lower()
    if not digests:
        raise ValueError("No supported Drive checksum.")
    return Entry(path, size, _modified(row["ModTime"]), object_id, source="drive", **digests)


class Drive:
    """An inventory never grants permission to trash an object."""

    def __init__(
        self,
        timeout: int = 3600,
        *,
        exclude=(),
        progress=None,
        checkers=DEFAULT_CHECKERS,
        tps=DEFAULT_TPS,
    ):
        self.progress = progress
        if type(timeout) is not int or not 1 <= timeout <= 86400:
            raise ValueError("Drive timeout must be between 1 and 86400 seconds.")
        self.timeout = timeout
        if (
            type(checkers) is not int
            or checkers not in CHECKERS
            or type(tps) is not int
            or tps not in TPS
        ):
            raise ValueError("Use 1 to 16 Drive checkers and 1 to 20 requests per second.")
        self.checkers = checkers
        self.tps = tps
        self.skipped = 0
        self._listing: subprocess.Popen | None = None
        self._cancelled = threading.Event()
        self.exclude = tuple(checked(path, missing=True, phone_read=True) for path in exclude)
        self.warnings: list[str] = []

    def cancel_inventory(self):
        """Interrupt a blocked metadata pipe when the concurrent local scan fails."""
        self._cancelled.set()
        process = self._listing
        if process is not None and process.poll() is None:
            process.kill()

    def reset_cancellation(self):
        self._cancelled.clear()

    @contextmanager
    def _run(self, *args: str) -> Iterator[IO[str]]:
        # Prevent ambient filters or logging options from changing which files
        # appear in the uniqueness check or redirecting a response to disk.
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.upper().startswith("RCLONE_") or k.upper().startswith("RCLONE_CONFIG")
        }
        attempts = "1" if args[0] == "deletefile" else "3"
        recursive = "--recursive" in args
        command = [
            *_command(self.exclude),
            *args,
            "--rc=false",
            f"--tpslimit={self.tps if recursive else DEFAULT_TPS}",
            "--retries",
            attempts,
            "--low-level-retries",
            attempts,
        ]
        timeout = self.timeout if recursive else min(self.timeout, 120)
        log.debug("rclone start operation=%s timeout=%ds attempts=%s", args[0], timeout, attempts)
        with subprocess.Popen(
            command,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            encoding="utf-8",
            errors="strict",
        ) as process:
            expired = threading.Event()
            finished = threading.Event()
            clock = self.progress.active_time if recursive and self.progress else time.monotonic
            deadline = clock() + timeout

            def expire():
                # The pipe can block while paused. Recheck active time before
                # declaring a timeout, without suspending live mutation deadlines.
                while (remaining := deadline - clock()) > 0:
                    if finished.wait(remaining):
                        return
                if process.poll() is None:
                    expired.set()
                    process.kill()

            timer = threading.Thread(target=expire, name="Drive deadline")
            timer.start()
            try:
                if args[0] in ("lsjson", "listremotes"):
                    self._listing = process
                    if self._cancelled.is_set():
                        raise InterruptedError("Drive inventory cancelled.")
                if process.stdout is None:
                    raise OSError("Cannot read rclone output.")
                yield process.stdout
                status = process.wait()
                log.debug("rclone exit operation=%s status=%d", args[0], status)
                if status:
                    raise OSError(f"rclone {args[0]} exited with status {status}.")
            finally:
                self._listing = None
                finished.set()
                if process.poll() is None:
                    process.kill()
                timer.join()
                if expired.is_set():
                    raise TimeoutError(f"rclone {args[0]} timed out after {timeout} seconds.")

    def _remotes(self) -> list[dict]:
        with self._run("listremotes", "--json") as stream:
            remotes = json.load(stream, object_pairs_hook=_unique)
        if not isinstance(remotes, list) or not all(isinstance(r, dict) for r in remotes):
            raise ValueError("Invalid rclone remote list.")
        return remotes

    @staticmethod
    def _direct(remotes: list[dict], name: str) -> bool:
        matches = [
            r
            for r in remotes
            if r.get("name") == name
            or (r.get("source") == "environment" and str(r.get("name")).casefold() == name.casefold())
        ]
        return len(matches) == 1 and matches[0].get("type") == "drive"

    def profiles(self) -> list[str]:
        """Offer only unambiguous Drive roots. Recheck the backend at scan time."""
        remotes = self._remotes()
        roots = []
        for remote in remotes:
            name = remote.get("name")
            if not isinstance(name, str) or ":" in name or not self._direct(remotes, name):
                continue
            try:
                roots.append(normalize(name + ":"))
            except ValueError:
                continue
        return sorted(roots, key=str.casefold)

    def _backend(self, path: str) -> None:
        name = path.partition(":")[0]
        if not self._direct(self._remotes(), name):
            raise ValueError(f"{name} must identify one direct Google Drive backend.")

    def _list(self, path: str, *options: str) -> Iterator[dict]:
        with self._run("lsjson", _connection(path), *_OPTIONS, *options) as stream:
            yield from _rows(stream)

    def inventory(self, remote: str) -> list[Entry]:
        self.warnings.clear()
        self.skipped = 0
        root = normalize(remote)
        self._backend(root)
        # Only the first colon separates the profile. A folder can itself end in ":".
        prefix = root + "/" if root.partition(":")[2] else root
        names: Counter[str] = Counter()
        ids: Counter[str] = Counter()
        candidates = []
        total = 0
        log.info("Drive listing checkers=%d tps=%d", self.checkers, self.tps)
        for row in self._list(
            root,
            "--recursive",
            "--fast-list",
            "--files-only",
            f"--checkers={self.checkers}",
            "--drive-list-chunk=1000",
            "--drive-fast-list-bug-fix=true",
            *_HASHES,
        ):
            total += 1
            if self.progress:
                self.progress.checkpoint()
                self.progress.advance()
            # Even a row without a checksum can make a name or ID ambiguous.
            relative = row.get("Path")
            log.log(TRACE, "Drive record=%d path=%r size=%r", total, relative, row.get("Size"))
            if isinstance(row.get("ID"), str):
                ids[row["ID"]] += 1
            if (
                not isinstance(relative, str)
                or not relative
                or relative.startswith("/")
                or "\\" in relative
            ):
                continue
            path = prefix + relative
            names[path] += 1
            try:
                if normalize(path) == path:
                    candidates.append(_entry(path, row))
            except (ValueError, KeyError, TypeError) as exc:
                log.log(TRACE, "Drive rejected path=%r reason=%r", path, exc)
                continue
        entries = [e for e in candidates if names[e.path] == 1 and ids[e.identity] == 1]
        log.info(
            "Drive inventory records=%d candidates=%d accepted=%d", total, len(candidates), len(entries)
        )
        if skipped := total - len(entries):
            self.skipped = skipped
            self.warnings.append(f"Skipped {skipped} ambiguous or incomplete Drive records in {root}.")
        return entries

    def verify(self, entry: Entry, *, owned=False) -> None:
        path = normalize(entry.path)
        name, relative = path.split(":", 1)
        if entry.source != "drive" or path != entry.path or not relative:
            raise ValueError("Expected a canonical Drive file path.")
        self._backend(path)
        # Drive permits identical names. A stat can silently select one of them.
        # Check each directory component and the file via shallow listings.
        parts = relative.split("/")
        for depth, leaf in enumerate(parts):
            folder = name + ":" + "/".join(parts[:depth])
            directory = depth < len(parts) - 1
            # The profile's owner-only setting can hide another object with
            # this name. Check all siblings before the separate ownership test.
            rows = self._list(
                folder,
                "--max-depth",
                "1",
                "--drive-auth-owner-only=false",
                *(() if directory else _HASHES),
            )
            found = [r for r in rows if r.get("Path") == leaf]
            if len(found) != 1 or found[0].get("IsDir") is not directory:
                raise ValueError(f"Missing or ambiguous Drive path {path}.")
        try:
            actual = _entry(path, found[0])
        except (KeyError, TypeError, ValueError) as exc:
            raise ValueError(f"Incomplete Drive metadata for {path}.") from exc
        if (
            actual.identity != entry.identity
            or actual.size != entry.size
            or actual.mtime_ns != entry.mtime_ns
            or actual.sha256 != entry.sha256
            or actual.md5 != entry.md5
        ):
            raise ValueError(f"Drive file changed since the scan: {path}")
        if owned:
            rows = self._list(folder, "--max-depth", "1", "--drive-auth-owner-only=true", *_HASHES)
            owned_rows = [r for r in rows if r.get("Path") == leaf]
            try:
                # Parse both observations strictly. Dict equality accepts 0 for
                # false and 1 for true even in malformed file metadata.
                confirmed = len(owned_rows) == 1 and _entry(path, owned_rows[0]) == actual
            except (KeyError, TypeError, ValueError):
                confirmed = False
            if not confirmed:
                raise ValueError(f"Drive ownership could not be verified: {path}")

    def trash(self, entry: Entry) -> None:
        if entry.protected:
            raise ValueError("Cannot trash a protected Drive file.")
        self.verify(entry)
        with self._run(
            "deletefile",
            _connection(entry.path),
            *_OPTIONS,
            "--drive-use-trash=true",
            "--backup-dir=",
            "--suffix=",
        ) as stream:
            stream.read()
