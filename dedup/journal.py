"""One exclusive journal per batch. Interrupted intents stay inspectable."""

import hashlib
import os
import re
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
        if os.fstat(self.stream.fileno()).st_nlink != 1:
            raise ValueError("Journal acquired another hardlink.")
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


def read(path: Path) -> list[dict]:
    """Ignore only an incomplete final line. A completed corrupt record stops all recovery."""
    records: dict[str, dict] = {}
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
                if op != pending or row != {
                    "v": 1,
                    "id": op,
                    "phase": "done",
                    "proof": records[op]["proof"],
                }:
                    raise ValueError("Journal outcome has no matching intent.")
                records[op]["phase"] = "done"
                pending = None
                continue
            proof = row.pop("proof", None)
            if (
                pending
                or op in records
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
                or row["action"] not in LOCAL | {"trash", "restore"}
                or not row["source"]
                or not row["identity"]
            ):
                raise ValueError("Invalid or conflicting journal intent.")
            records[op] = {**row, "proof": proof}
            pending = op
    return list(records.values())
