"""Disposable, size-ordered scan index. No scan database is used for execution."""

import json
import sqlite3
import tempfile
from collections import Counter
from contextlib import ExitStack, contextmanager
from dataclasses import fields
from itertools import batched
from pathlib import Path

from . import filesystem as fs
from .model import Entry
from .progress import disk as volume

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
            CREATE TABLE samples(size INTEGER, token TEXT, body TEXT, volume TEXT);
            CREATE INDEX sample_key ON samples(size, token);
            CREATE TABLE digests(size INTEGER, token TEXT, body TEXT);
            CREATE INDEX digest_key ON digests(size, token);
        """)
        yield db


def match_sizes(db, evidence: list[Entry]) -> set[int]:
    """Discard Drive singletons only if there is no local file of that size."""
    if not evidence:
        return set()
    counts = Counter(entry.size for entry in evidence)
    shared = set()
    if db.execute("SELECT 1 FROM files LIMIT 1").fetchone():
        # Probe the leading column of the local primary key. Avoid growing the
        # candidates table with potentially millions of Drive-only sizes.
        shared = {
            size
            for size in counts
            if db.execute("SELECT 1 FROM files WHERE size=? LIMIT 1", (size,)).fetchone()
        }
        db.executemany("INSERT OR IGNORE INTO candidates VALUES (?)", ((s,) for s in shared))
    evidence[:] = [e for e in evidence if counts[e.size] > 1 or e.size in shared]
    return shared


def store(db, table, entry, token):
    # Entry is immutable. Avoid recursively copying every field before encoding.
    body = {name: getattr(entry, name) for name in _ENTRY_FIELDS}
    row = (entry.size, token, json.dumps(body, separators=(",", ":")))
    if table == "samples":
        db.execute("INSERT INTO samples VALUES (?,?,?,?)", (*row, volume(entry.path)))
    else:
        db.execute("INSERT INTO digests VALUES (?,?,?)", row)


def sample_totals(db):
    # A match can span drives. Count each matching file on its own volume.
    totals: Counter[str] = Counter()
    for size, drive in db.execute("""
        SELECT size, volume FROM samples AS s
        WHERE s.token='' OR EXISTS (SELECT 1 FROM samples AS t
          WHERE t.size=s.size AND t.token=s.token AND t.rowid<>s.rowid)
    """):
        totals[drive] += size
    return totals


def repeated(db, table):
    # Stream only matching keys. The covering index avoids a full in-memory sort.
    # An empty sample token marks an unsampled local file with a Drive size match.
    force = " OR token=''" if table == "samples" else ""
    query = f"""SELECT items.body FROM
        (SELECT size,token FROM {table} GROUP BY size,token HAVING count(*)>1{force}) AS matches
        CROSS JOIN {table} AS items
        WHERE items.size=matches.size AND items.token=matches.token"""
    for (body,) in db.execute(query):
        fields = json.loads(body)
        fields["peers"] = tuple(fields["peers"])
        yield Entry(**fields)
