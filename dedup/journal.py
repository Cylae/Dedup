"""One exclusive journal per batch. Interrupted intents stay inspectable."""

import hashlib
import os
import re
from collections import Counter
from collections.abc import Iterator
from contextlib import contextmanager
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from . import filesystem as fs
from .diagnostics import log
from .progress import Stopped
from .storage import VAULT, encode, mkdir, parse, single

LOCAL = {"delete", "quarantine", "hardlink", "migrate", "drivefs"}
DIRECTORY = {"migrate", "drivefs"}


def staged(source: Path, operation: str) -> Path:
    return source.parent / VAULT / operation


def new_id() -> str:
    return uuid4().hex


def _proof(record: dict) -> str:
    return hashlib.sha256(encode(record)).hexdigest()


class Journal:
    def __init__(self, state: Path):
        stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
        self.path = state / "sessions" / f"{stamp}-{new_id()}.jsonl"

    def __enter__(self):
        mkdir(self.path.parent)
        self.stream = self.path.open("xb", buffering=0)
        return self

    def __exit__(self, kind, error, tb):
        self.stream.close()
        if isinstance(error, Stopped):
            raise Stopped(
                f"Stopped at a safe checkpoint. Inspect the journal at {self.path}."
            ) from error
        if kind and issubclass(kind, (OSError, ValueError, RuntimeError, KeyboardInterrupt)):
            raise RuntimeError(
                f"Batch stopped. Inspect {self.path}. {error or 'Interrupted.'}"
            ) from error

    def _write(self, record):
        info = os.fstat(self.stream.fileno())
        if info.st_nlink != 1:
            raise ValueError("Journal acquired another hardlink.")
        if info.st_size != self.stream.tell() or not os.path.samestat(info, self.path.lstat()):
            raise ValueError("Journal was resized or replaced while the batch was running.")
        data = encode(record) + b"\n"
        if self.stream.write(data) != len(data):
            raise OSError("Short journal write.")
        os.fsync(self.stream.fileno())

    @contextmanager
    def operation(self, action, source, *, identity, size, digest, destination="", operation=None):
        op = operation or new_id()
        intent = {
            "v": 1,
            "id": op,
            "phase": "intent",
            "action": action,
            "source": str(source),
            "identity": identity,
            "size": size,
            "digest": digest,
            "destination": str(destination),
        }
        proof = _proof(intent)
        self._write({**intent, "proof": proof})
        log.debug(
            "journal intent id=%s action=%s source=%r destination=%r bytes=%d",
            op,
            action,
            str(source),
            str(destination),
            size,
        )
        yield op
        self._write({"v": 1, "id": op, "phase": "done", "proof": proof})
        log.debug("journal done id=%s", op)


def _records(path: Path) -> Iterator[dict]:
    """Validate consecutive intent/outcome pairs. Keep only the IDs for duplicate checks."""
    seen: set[str] = set()
    pending = None
    with fs.lease(single(path)) as stream:
        for line in stream:
            if not line.endswith(b"\n"):
                break
            row = parse(line)
            if (
                not isinstance(row, dict)
                or type(row.get("v")) is not int
                or row["v"] != 1
                or not isinstance(row.get("id"), str)
                or not re.fullmatch("[a-f0-9]{32}", row["id"])
                or row["id"] == "0" * 32
            ):
                raise ValueError("Invalid journal version or operation ID.")
            op = row["id"]
            if row.get("phase") == "done":
                if pending is None or row != {
                    "v": 1,
                    "id": pending["id"],
                    "phase": "done",
                    "proof": pending["proof"],
                }:
                    raise ValueError("Journal outcome has no matching intent.")
                pending["phase"] = "done"
                yield pending
                pending = None
                continue
            proof = row.pop("proof", None)
            if (
                pending
                or op in seen
                or row.get("phase") != "intent"
                or proof != _proof(row)
                or set(row)
                != {"v", "id", "phase", "action", "source", "destination", "identity", "size", "digest"}
                or type(row["size"]) is not int
                or row["size"] < 0
                or not all(
                    isinstance(row[k], str)
                    for k in ("action", "source", "destination", "identity", "digest")
                )
                or row["action"] not in LOCAL | {"trash", "restore", "backup"}
                or not row["source"]
                or not row["identity"]
            ):
                raise ValueError("Invalid or conflicting journal intent.")
            seen.add(op)
            pending = {**row, "proof": proof}
    if pending is not None:
        yield pending


def read(path: Path) -> list[dict]:
    """Validate the entire journal before any of its operations can be restored."""
    return list(_records(path))


def recovery_candidate(row: dict) -> bool:
    """Only interrupted replacements or deletions may have retained a staged copy."""
    return row["action"] in LOCAL and (
        row["action"] not in ("hardlink", "delete") or row["phase"] == "intent"
    )


def session_summary(path: Path) -> dict:
    """Summarize validated records without opening staged files or contacting Drive."""
    actions: Counter[str] = Counter()
    completed = candidates = 0
    for row in _records(path):
        actions[row["action"]] += 1
        completed += row["phase"] == "done"
        candidates += recovery_candidate(row)
    return {
        "completed": completed,
        "uncertain": actions.total() - completed,
        "recovery_candidates": candidates,
        "actions": dict(actions),
    }
