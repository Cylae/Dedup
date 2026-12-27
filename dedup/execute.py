"""Validate the batch as a whole, then hold verified endpoints across each operation."""

import os
from collections import Counter, defaultdict
from contextlib import ExitStack, contextmanager
from pathlib import Path

from . import filesystem as fs
from .journal import Journal, staged
from .model import Action, Entry
from .plan import matches
from .scan import assert_current, hashes
from .storage import Policy, check_quarantine, mkdir


def _check_names(path: Path, expected: set[Path]):
    # Windows enumeration already verifies every alias against the original ID.
    if path not in expected or path.lstat().st_nlink != len(expected):
        raise ValueError(f"Hardlink names changed: {path}")
    if len(expected) == 1:
        return
    if os.name == "nt":
        valid = set(fs.peers(path)) == expected
    else:
        current = fs.identity(path)
        valid = all(fs.identity(name) == current for name in expected)
    if not valid:
        raise ValueError(f"Hardlink names changed: {path}")


@contextmanager
def _verified(entry: Entry, client, expected: set[Path], *, target: Path | None = None):
    if entry.source == "drive":
        client.verify(entry)
        yield
        return
    path = fs.checked(target or entry.path)
    with fs.lease(path, movable=target is not None) as stream:
        assert_current(entry, path)
        _check_names(path, expected)
        if hashes(stream) != (entry.sha256, entry.md5):
            raise ValueError(f"Content changed: {path}")
        assert_current(entry, path)
        yield


def validate(rows: list[Action], policy: Policy, state: Path, allow_peers: bool, client, progress=None):
    targets = {r.target.key for r in rows}
    if len(targets) != len(rows) or targets.intersection(r.survivor.key for r in rows):
        raise ValueError("Repeated target or a survivor is also a target.")
    checked_parents: set[Path] = set()
    checked_owners: set[Entry] = set()
    capacity: Counter[tuple[str, str]] = Counter()
    for row in progress.track("Validating", rows, "actions") if progress else rows:
        a, b = row.survivor, row.target
        if not matches(a, b) or b.protected or not b.covered:
            raise ValueError(f"Ineligible target or mismatched pair: {b.path}")
        for e in (a, b):
            if e.source == "local":
                if (
                    e.path not in e.peers
                    or e.links != len(set(e.peers))
                    or any(policy.blocked(Path(n), state) for n in e.peers)
                ):
                    raise ValueError(f"Blocked or incomplete peer set: {e.path}")
                protected = any(policy.protected(n) for n in e.peers)
            elif e.source == "drive":
                if policy.excludes_drive(e.path):
                    raise ValueError(f"Excluded Drive path: {e.path}")
                protected = policy.protected(e.path, cloud=True)
            else:
                raise ValueError("Unexpected location.")
            if protected and (e == b or row.action == "hardlink"):
                raise ValueError(f"Protected file: {e.path}")
        if b.source == "local":
            for name in b.peers:
                target = Path(name)
                if target.parent not in checked_parents:
                    check_quarantine(target, state, policy)
                    checked_parents.add(target.parent)
        if row.action == "hardlink":
            capacity[a.key] += 1
            if (
                a.protected
                or not a.covered
                or a.source != "local"
                or b.source != "local"
                or a.links + capacity[a.key] > 1023
                or not fs.linkable(Path(a.path), Path(b.path))
            ):
                raise ValueError("Cannot share data for this pair.")
        elif row.action == "trash" and b.source == "drive":
            continue
        elif row.action == "delete":
            if (
                a.source != "drive"
                or b.source != "local"
                or not a.sha256
                or a.sha256 != b.sha256
                or b.links != 1
                or not fs.plain(Path(b.path))
            ):
                raise ValueError(
                    "Deletion requires a verified Drive copy and a plain single-link local file."
                )
            if a not in checked_owners:
                client.verify(a, owned=True)
                checked_owners.add(a)
        elif row.action != "quarantine" or b.source != "local" or (b.links > 1 and not allow_peers):
            raise ValueError("Invalid operation or missing peer authorization.")


def _swap(a: Entry, b: Entry, path: Path, backup: Path, names: set[Path]):
    survivor = Path(a.path)
    if not fs.linkable(survivor, path):
        raise ValueError(f"Hardlink metadata changed: {path}")
    fs.rename(path, backup)
    try:
        if not fs.linkable(survivor, backup):
            raise ValueError("Backup metadata changed.")
        os.link(survivor, path)
        if fs.identity(path) != a.identity or fs.identity(backup) != b.identity:
            raise ValueError("Unexpected file after linking.")
        _check_names(survivor, names | {path})
        fs.discard(backup)
        names.add(path)
    except BaseException:
        # Never unlink an unexpected occupant. The journal points to the retained backup.
        if not path.exists() and backup.exists():
            fs.rename(backup, path)
        raise


def apply(rows: list[Action], state: Path, policy: Policy, client, *, allow_peers: bool, progress=None):
    validate(rows, policy, state, allow_peers, client, progress)
    if not rows:
        return {"completed": 0, "journal": None}
    if progress:
        progress.checkpoint()
    additions: defaultdict[tuple[str, str], set[Path]] = defaultdict(set)
    # Retain exactly one Windows survivor lease. It denies writes and deletes through
    # every name of the file. POSIX advisory locks and Drive metadata need fresh reads.
    held = None
    with Journal(state) as journal, ExitStack() as lease:
        for row in progress.track("Applying", rows, "actions") if progress else rows:
            a, b = row.survivor, row.target
            names = set(map(Path, a.peers)) | additions[a.key]
            reusable = os.name == "nt" and a.source == "local"
            if held != a:
                lease.close()
                # Permanent deletion already checked ownership in preflight.
                # The last check follows target hashing, immediately before staging.
                if row.action != "delete":
                    lease.enter_context(_verified(a, client, names))
                held = a if reusable else None
            else:
                path = Path(a.path)
                assert_current(a, path)
                _check_names(path, names)
            if row.action == "trash":
                with journal.operation(
                    "trash",
                    b.path,
                    identity=b.identity,
                    size=b.size,
                    digest=b.sha256 or b.md5,
                    destination=a.path,
                ):
                    client.trash(b)
                continue
            remaining = set(map(Path, b.peers))
            for path in sorted(remaining):
                with _verified(b, client, remaining, target=path):
                    with journal.operation(
                        row.action,
                        path,
                        identity=b.identity,
                        size=b.size,
                        digest=b.sha256,
                        destination=a.path,
                    ) as op:
                        backup = staged(path, op)
                        if policy.protected(str(backup)) or policy.blocked_by_exclusion(backup, state):
                            raise ValueError("Cannot stage in a protected or excluded directory.")
                        mkdir(backup.parent)
                        # Hashing a large target and flushing its intent can take time.
                        # A new hardlink can appear even while a write-denying lease is held.
                        if a.source == "local":
                            assert_current(a, Path(a.path))
                            _check_names(Path(a.path), names)
                        elif row.action == "delete":
                            client.verify(a, owned=True)
                        else:
                            client.verify(a)
                        _check_names(path, remaining)
                        if row.action == "hardlink":
                            _swap(a, b, path, backup, names)
                            additions[a.key].add(path)
                        else:
                            fs.rename(path, backup)
                            remaining.remove(path)
                            remaining.add(backup)
                            _check_names(backup, remaining)
                            if row.action == "delete":
                                # A failed check leaves the staged file recoverable by intent.
                                assert_current(b, backup, check_links=True)
                                if not fs.plain(backup):
                                    raise ValueError("Cannot discard additional file streams.")
                                fs.discard(backup)
    return {"completed": len(rows), "journal": str(journal.path)}
