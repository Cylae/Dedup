"""Index distinct files, eliminate unequal candidates cheaply and group full digests."""

import hashlib
import os
import re
import stat
import time
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import replace
from itertools import batched, chain, groupby, islice
from pathlib import Path

from . import catalog, media
from . import filesystem as fs
from .diagnostics import TRACE, log
from .model import Entry, Group, Scan
from .progress import disk
from .storage import Policy, encode, locked, publish, read_json

WINDOW = 64 * 1024
BLOCK = 1024 * 1024


def hashes(stream, advance=None) -> tuple[str, str]:
    sha = hashlib.sha256()
    md5 = hashlib.md5(usedforsecurity=False)
    # Avoid a megabyte allocation for every tiny file and its EOF probe.
    request = WINDOW
    while block := stream.read(request):
        sha.update(block)
        md5.update(block)
        if advance:
            advance(len(block))
        request = BLOCK if len(block) == request else WINDOW
    return sha.hexdigest(), md5.hexdigest()


def rank(entry: Entry, policy: str) -> tuple:
    preference = {
        "local": entry.source != "local",
        "drive": entry.source != "drive",
        "oldest": entry.mtime_ns,
        "newest": -entry.mtime_ns,
        "shortest": len(entry.path),
    }[policy]
    return not entry.protected, preference, entry.mtime_ns, len(entry.path), entry.path


def _group(entries: list[Entry], algorithm: str, digest: str, keep: str) -> Group:
    ranked = tuple(sorted(entries, key=lambda e: rank(e, keep)))
    sources = {e.source for e in entries}
    kind = "mixed" if len(sources) > 1 else ranked[0].source
    potential = sum(e.size for e in ranked[1:] if e.covered and not e.protected)
    evidence = "sha256" if all(e.sha256 for e in entries) else "md5"
    return Group(f"{ranked[0].size}-{algorithm}-{digest}", ranked, evidence, kind, potential)


def group_by_digest(entries: list[Entry], keep: str) -> list[Group]:
    """An MD5-only object may join a single, unambiguous SHA-256 bucket."""
    strong = defaultdict(list)
    weak = defaultdict(list)
    candidates = defaultdict(set)
    for e in entries:
        if e.sha256:
            strong[e.size, e.sha256].append(e)
            if e.md5:
                candidates[e.size, e.md5].add(e.sha256)
        elif e.md5 and e.source == "drive":
            weak[e.size, e.md5].append(e)
    result = []
    for (size, md5), bucket in weak.items():
        known = candidates[size, md5]
        if len(known) > 1:
            continue
        if known:
            peers = strong[size, next(iter(known))]
            if all(e.md5 == md5 for e in peers):
                peers.extend(bucket)
                continue
        if len(bucket) > 1:
            result.append(_group(bucket, "md5", md5, keep))
    for (_, sha), bucket in strong.items():
        if len(bucket) > 1:
            result.append(_group(bucket, "sha256", sha, keep))
    return sorted(result, key=lambda g: (-g.potential, g.id))


def assert_current(entry: Entry, path: Path, *, check_links=False):
    st = path.stat(follow_symlinks=False)
    if (
        fs.unsafe(st)
        or not stat.S_ISREG(st.st_mode)
        or st.st_size != entry.size
        or st.st_mtime_ns != entry.mtime_ns
        or (check_links and st.st_nlink != entry.links)
        or fs.stat_identity(st) != entry.identity
    ):
        raise ValueError(f"File changed: {path}")


def recheck_duplicates(scan: Scan, keep: str, *, progress=None) -> None:
    """Give comparisons and their saved preview the same set of current copies."""
    groups: list[Group] = []
    before = scan.stats["skipped"]
    for group in progress.track("Rechecking", scan.groups, "groups") if progress else scan.groups:
        remaining = []
        for entry in group.entries:
            if entry.source == "local":
                try:
                    assert_current(entry, Path(entry.path), check_links=True)
                except (OSError, ValueError) as exc:
                    log.warning("recheck skipped path=%r reason=%r", entry.path, exc)
                    scan.stats["skipped"] += 1
                    if len(scan.warnings) < 100:
                        scan.warnings.append(f"{entry.path}: {exc}")
                    continue
            remaining.append(entry)
        if len(remaining) == len(group.entries):
            groups.append(group)
        elif len(remaining) > 1:
            groups.extend(group_by_digest(remaining, keep))
    if scan.stats["skipped"] == before:
        return
    groups.sort(key=lambda g: (-g.potential, g.id))
    scan.groups = groups
    scan.stats["groups"] = len(groups)
    scan.stats["potential"] = sum(g.potential for g in groups)


def _read(entry: Entry, quick: bool, cache: dict | None, pinned=None, advance=None):
    path = Path(entry.path)
    with fs.lease(path, pinned=pinned) as stream:
        assert_current(entry, path, check_links=True)
        changed = fs.change_ns(path) if cache is not None and not quick else 0
        key = f"{entry.identity}:{entry.size}:{entry.mtime_ns}:{changed}"
        cached = cache.get(key) if changed and cache is not None else None
        value: str | tuple[str, str]
        if quick:
            first = stream.read(WINDOW)
            stream.seek(-WINDOW, os.SEEK_END)
            value = hashlib.sha256(first + stream.read(WINDOW)).hexdigest()
        elif (
            isinstance(cached, list)
            and len(cached) == 2
            and all(isinstance(d, str) for d in cached)
            and re.fullmatch("[0-9a-f]{64}", cached[0])
            and re.fullmatch("[0-9a-f]{32}", cached[1])
        ):
            value = (cached[0], cached[1])
        else:
            cached = None
            value = hashes(stream, advance) if advance else hashes(stream)
        assert_current(entry, path, check_links=True)
        if changed and changed != fs.change_ns(path):
            raise ValueError(f"File changed during hashing: {path}")
        return value, key if changed else None, bool(cached)


class Scanner:
    def __init__(
        self,
        state: Path,
        policy: Policy,
        *,
        include_empty=False,
        jobs="auto",
        cache=False,
        progress=None,
    ):
        if jobs != "auto" and (type(jobs) is not int or not 1 <= jobs <= 4):
            raise ValueError("Choose between one and four hashing workers.")
        self.state = state
        self.policy = policy
        self.empty = include_empty
        self.jobs = jobs
        self.cache = cache
        self.progress = progress
        self._reset()

    def _reset(self):
        self.limits = {}
        self.stats = Counter(
            indexed=0, skipped=0, local=0, drive=0, peers=0, samples=0, hashed=0, hits=0
        )
        self.warnings = []

    def _skip(self, path, error):
        log.warning("skipped path=%r reason=%r", str(path), error)
        self.stats["skipped"] += 1
        if len(self.warnings) < 100:
            self.warnings.append(f"{path}: {error}")

    def _size(self, size: int) -> bool:
        return size >= self.policy.min_size and (size > 0 or self.empty)

    def _walk(self, roots):
        directories = []
        seen = set()
        for value in roots:
            root = fs.checked(value)
            log.debug("inventory root=%r", str(root))
            if self.policy.blocked(root, self.state):
                raise ValueError(f"Excluded scan root: {root}")
            info = root.lstat()
            if stat.S_ISDIR(info.st_mode):
                directories.append(root)
            elif stat.S_ISREG(info.st_mode) and self._size(info.st_size):
                yield info.st_size, str(root)
        while directories:
            parent = directories.pop()
            if parent in seen:
                continue
            seen.add(parent)
            log.log(TRACE, "directory path=%r", parent)
            blocked = self.policy.child_filter(parent, self.state)
            try:
                # On Windows the directory listing already contains size and attributes.
                with os.scandir(fs.checked(parent)) as items:
                    for item in items:
                        try:
                            info = item.stat(follow_symlinks=False)
                            if fs.unsafe(info):
                                self._skip(item.path, "Link, placeholder or unsafe attributes")
                                continue
                            directory = stat.S_ISDIR(info.st_mode)
                            if not directory and not self._size(info.st_size):
                                log.log(TRACE, "filtered size=%d path=%r", info.st_size, item.path)
                                continue
                            if blocked(item.name):
                                log.log(TRACE, "excluded path=%r", item.path)
                                continue
                            if directory:
                                directories.append(Path(item.path))
                            else:
                                log.log(TRACE, "indexed bytes=%d path=%r", info.st_size, item.path)
                                yield info.st_size, item.path
                        except (OSError, ValueError) as exc:
                            self._skip(item.path, exc)
            except (OSError, ValueError) as exc:
                self._skip(parent, exc)

    def _inventory(self, roots):
        if not self.progress or not roots:
            yield from self._walk(roots)
            return
        self.progress.start("Indexing")
        pending: Counter[str] = Counter()
        for size, path in self._walk(roots):
            key = disk(path)
            pending[key] += 1
            if pending[key] == 128:
                self.progress.advance(key, pending[key])
                pending[key] = 0
            yield size, path
        for key, count in pending.items():
            self.progress.advance(key, count)
        self.progress.finish()

    def _local(self, db, size, paths):
        visited: set[Path] = set()
        for batch in batched(paths, 256):
            with fs.scan_parents([name for _, name in batch]) as pinned:
                checked = list(self._inspect(db, size, batch, visited, pinned))
            if self.progress and len(checked) != len(batch):
                kept = {entry.path for entry in checked}
                for _, name in batch:
                    if name not in kept:
                        self.progress.advance(disk(name))
            yield from checked

    def _inspect(self, db, size, paths, visited, pinned):
        for _, name in paths:
            path = Path(name)
            if path in visited:
                continue
            try:
                st = fs.checked(path, pinned=pinned).lstat()
                if fs.unsafe(st) or st.st_size != size or not stat.S_ISREG(st.st_mode):
                    raise ValueError("File changed during inventory")
                names = {path}
                covered = True
                if st.st_nlink > 1:
                    if os.name == "nt":
                        names = set(fs.peers(path))
                    else:
                        for (other,) in db.execute("SELECT path FROM files WHERE size=?", (size,)):
                            if os.path.samestat(st, os.lstat(other)):
                                names.add(Path(other))
                    visited.update(names)
                    if len(names) != st.st_nlink or path not in names:
                        raise ValueError("Cannot establish the complete peer set")
                    if any(self.policy.blocked(p, self.state) for p in names):
                        continue
                    covered = all(
                        db.execute(
                            "SELECT 1 FROM files WHERE size=? AND path=?", (size, str(p))
                        ).fetchone()
                        for p in names
                    )
                    self.stats["peers"] += len(names) - 1
                protected = any(self.policy.protected(str(p)) for p in names)
                log.log(
                    TRACE,
                    "candidate path=%r links=%d protected=%s covered=%s",
                    name,
                    st.st_nlink,
                    protected,
                    covered,
                )
                self.stats["local"] += 1
                yield Entry(
                    name,
                    size,
                    st.st_mtime_ns,
                    fs.stat_identity(st),
                    peers=tuple(sorted(map(str, names))),
                    links=st.st_nlink,
                    protected=protected,
                    covered=covered,
                )
            except (OSError, ValueError) as exc:
                self._skip(path, exc)

    def _candidates(self, db, remote_sizes):
        query = """SELECT files.size,path FROM candidates CROSS JOIN files
                   WHERE files.size=candidates.size ORDER BY candidates.size"""
        for size, paths in groupby(db.execute(query), key=lambda row: row[0]):
            local = self._local(db, size, paths)
            first = list(islice(local, 2))
            if len(first) > 1 or size in remote_sizes:
                yield from chain(first, local)
            elif first and self.progress:
                self.progress.advance(disk(first[0].path))

    def _remote(self, client, remote):
        for entry in client.inventory(remote):
            if self._size(entry.size) and Path(entry.path).suffix.lower() not in self.policy.exclude_ext:
                yield replace(entry, protected=self.policy.protected(entry.path, cloud=True))
        for message in client.warnings:
            self._skip("Drive", message)

    def _tracked_hash(self, entry, cache, pinned):
        key = disk(entry.path)
        consumed = 0

        def advance(amount):
            nonlocal consumed
            consumed += amount
            self.progress.advance(key, amount)

        try:
            result = _read(entry, False, cache, pinned, advance)
        except (ValueError, OSError):
            self.progress.advance(key, max(0, entry.size - consumed))
            raise
        # Cache hits resolve the remaining logical bytes without disk reads.
        if consumed < entry.size:
            advance(entry.size - consumed)
        return result

    def _process(self, entries, quick, cache, stack, pools, *, full_pass=False):
        def work(chunk):
            results = []
            with fs.scan_parents([entry.path for entry in chunk]) as pinned:
                for entry in chunk:
                    started = time.monotonic()
                    log.log(
                        TRACE, "read start path=%r bytes=%d sample=%s", entry.path, entry.size, quick
                    )
                    try:
                        if full_pass and self.progress:
                            result = self._tracked_hash(entry, cache, pinned)
                        else:
                            result = _read(entry, quick, cache, pinned)
                        results.append((entry, result))
                        elapsed = time.monotonic() - started
                        log.log(
                            TRACE,
                            "read done path=%r cache_hit=%s elapsed=%.4fs",
                            entry.path,
                            result[2],
                            elapsed,
                        )
                        if elapsed >= 2:
                            log.debug(
                                "slow read path=%r bytes=%d elapsed=%.3fs",
                                entry.path,
                                entry.size,
                                elapsed,
                            )
                    except (OSError, ValueError) as exc:
                        results.append((entry, exc))
                    if self.progress and not full_pass:
                        self.progress.advance(disk(entry.path))
            return results

        for batch in batched(entries, 256):
            largest = max(entry.size for entry in batch)
            n = self.jobs
            if n == "auto":
                n = media.workers(batch, self.limits)
                # These updates are too small for hashlib to release the GIL.
                if largest < 2048:
                    n = 1
            # Keep large full reads independently schedulable across the workers.
            width = min(32, max(1, len(batch) // n))
            if not quick and largest > BLOCK:
                width = 1
            log.debug(
                "batch files=%d largest=%d sample=%s full_pass=%s workers=%d chunk=%d",
                len(batch),
                largest,
                quick,
                full_pass,
                n,
                width,
            )
            chunks = batched(batch, width)
            if n == 1:
                results = map(work, chunks)
            else:
                if n not in pools:
                    pools[n] = stack.enter_context(ThreadPoolExecutor(max_workers=n))
                results = pools[n].map(work, chunks)
            for entry, result in chain.from_iterable(results):
                if isinstance(result, Exception):
                    self._skip(entry.path, result)
                else:
                    yield entry, result

    def _full(self, db, remote_sizes, stack, pools):
        for batch in batched(self._candidates(db, remote_sizes), 256):
            sample = []
            for entry in batch:
                if entry.size in remote_sizes or entry.size <= 2 * WINDOW:
                    yield entry
                else:
                    sample.append(entry)
            if sample:
                for entry, (digest, _, _) in self._process(sample, True, None, stack, pools):
                    self.stats["samples"] += 1
                    catalog.store(db, "samples", entry, digest)

    def _digests(self, db, remote_sizes, cache, stack, pools):
        if self.progress:
            volume = "substr(path,1,2)" if os.name == "nt" else "'/'"
            # Stream drive labels to avoid an unbounded SQLite GROUP BY sort.
            totals = Counter(
                row[0]
                for row in db.execute(f"""SELECT {volume} FROM candidates CROSS JOIN files
                WHERE files.size=candidates.size""")
            )
            if totals:
                self.progress.start("Checking", totals)
        full = self._full(db, remote_sizes, stack, pools)
        yield from self._process(full, False, cache, stack, pools)
        if self.progress:
            self.progress.finish()
            totals = catalog.sample_totals(db)
            if totals:
                self.progress.start("Hashing", totals, "bytes")
        matched = catalog.repeated(db, "samples")
        yield from self._process(matched, False, cache, stack, pools, full_pass=True)
        if self.progress:
            self.progress.finish()

    def run(self, roots, *, client=None, remote=None) -> Scan:
        self._reset()
        if not roots and not remote:
            raise ValueError("Specify at least one local path or --drive.")
        if remote and client is None:
            raise ValueError("A Drive client is required for remote scans.")
        self.policy.guard_state(self.state)
        log.info(
            "scan started roots=%r remote=%r jobs=%s cache=%s", roots, remote, self.jobs, self.cache
        )
        if self.progress and remote:
            self.progress.start("Google Drive", unit="records")
        evidence = list(self._remote(client, remote)) if remote else []
        if self.progress and remote:
            self.progress.finish()
        self.stats["drive"] = len(evidence)
        remote_sizes = {e.size for e in evidence}
        cache_file = self.state / "hashes.json"
        cache: dict | None = {} if self.cache else None
        if self.cache and fs.checked(cache_file, missing=True).exists():
            cache = read_json(cache_file)
            if not isinstance(cache, dict):
                raise ValueError("Invalid hash cache.")
        refreshed = {}
        with catalog.inventory(self._inventory(roots), self.state) as db, ExitStack() as stack:
            log.debug("local inventory ready remote_sizes=%d", len(remote_sizes))
            pools: dict[int, ThreadPoolExecutor] = {}
            db.executemany("INSERT OR IGNORE INTO candidates VALUES (?)", ((s,) for s in remote_sizes))
            self.stats["local"] = db.execute(
                "SELECT count(*) FROM files WHERE size NOT IN (SELECT size FROM candidates)"
            ).fetchone()[0]
            for entry, (digests, key, hit) in self._digests(db, remote_sizes, cache, stack, pools):
                self.stats["hits" if hit else "hashed"] += 1
                entry = replace(entry, sha256=digests[0], md5=digests[1])
                if entry.size in remote_sizes:
                    evidence.append(entry)
                else:
                    catalog.store(db, "digests", entry, entry.sha256)
                if key:
                    refreshed[key] = digests
            evidence.extend(catalog.repeated(db, "digests"))
        log.debug("grouping entries=%d stats=%s", len(evidence), dict(self.stats))
        self.stats["indexed"] = self.stats["local"] + self.stats["drive"]
        groups = group_by_digest(evidence, self.policy.keep)
        self.stats["groups"] = len(groups)
        self.stats["potential"] = sum(g.potential for g in groups)
        if self.cache:
            with locked(self.state):
                publish(cache_file, encode(refreshed), replace=True)
        log.info("grouping done stats=%s", dict(self.stats))
        return Scan(groups, dict(self.stats), self.warnings)
