"""Disposable, size-ordered scan index. No scan database is used for execution."""

import json
import sqlite3
import tempfile
from contextlib import ExitStack, contextmanager
from dataclasses import fields
from itertools import batched
from pathlib import Path

from . import filesystem as fs
from .model import Entry

MEMORY_LIMIT = 32768
_ENTRY_FIELDS = tuple(field.name for field in fields(Entry))


def _open(stack, path):
    db = sqlite3.connect(path)
    stack.callback(db.close)
    db.executescript("""
        PRAGMA temp_store=MEMORY;
        PRAGMA cache_size=-8192;
        PRAGMA journal_mode=OFF;
        PRAGMA synchronous=OFF;
    """)
    return db


@contextmanager
def inventory(paths, state: Path):
    # The scratch index is private, disposable and never reopened after failure.
    with ExitStack() as stack:
        db = _open(stack, ":memory:")
        db.execute("CREATE TABLE files(size INTEGER, path TEXT, PRIMARY KEY(size,path)) WITHOUT ROWID")
        count = 0
        for batch in batched(paths, 2048):
            if count <= MEMORY_LIMIT < count + len(batch):
                # Preview with a new nested --state must not create the state tree.
                parent = next(p for p in (state, *state.parents) if p.is_dir())
                folder = stack.enter_context(
                    tempfile.TemporaryDirectory(prefix=".dedup-tmp-", dir=fs.checked(parent))
                )
                disk = _open(stack, Path(folder) / "index.db")
                db.commit()
                db.backup(disk)
                db.close()
                db = disk
            db.executemany("INSERT OR IGNORE INTO files VALUES (?,?)", batch)
            count += len(batch)
        db.executescript("""
            CREATE TABLE candidates(size INTEGER PRIMARY KEY);
            INSERT INTO candidates SELECT size FROM files GROUP BY size HAVING count(*)>1;
            CREATE TABLE samples(size INTEGER, token TEXT, body TEXT);
            CREATE INDEX sample_key ON samples(size, token);
            CREATE TABLE digests(size INTEGER, token TEXT, body TEXT);
            CREATE INDEX digest_key ON digests(size, token);
        """)
        yield db


def store(db, table, entry, token):
    # Entry is immutable. Avoid recursively copying every field before encoding.
    body = {name: getattr(entry, name) for name in _ENTRY_FIELDS}
    db.execute(
        f"INSERT INTO {table} VALUES (?,?,?)",
        (entry.size, token, json.dumps(body, separators=(",", ":"))),
    )


def repeated(db, table):
    # Stream only matching keys. The covering index avoids a full in-memory sort.
    keys = db.execute(f"SELECT size,token FROM {table} GROUP BY size,token HAVING count(*)>1")
    for key in keys:
        for (body,) in db.execute(f"SELECT body FROM {table} WHERE size=? AND token=?", key):
            fields = json.loads(body)
            fields["peers"] = tuple(fields["peers"])
            yield Entry(**fields)
