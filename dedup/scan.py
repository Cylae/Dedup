"""Index distinct files, eliminate unequal candidates cheaply and group full digests."""

import hashlib
import os
import re
import stat
import threading
import time
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing, contextmanager
from dataclasses import replace
from itertools import batched, chain, groupby, islice, zip_longest
from pathlib import Path
from queue import Empty, Full, Queue

from . import catalog, filetypes, media
from . import filesystem as fs
from .diagnostics import TRACE, log
from .model import Entry, Group, Scan
from .phone import Storage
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
        elif e.md5 and e.source == "drive":
            weak[e.size, e.md5].append(e)
    # Only MD5-only Drive records need the secondary ambiguity index.
    if weak:
        for e in entries:
            if e.sha256 and e.md5 and (e.size, e.md5) in weak:
                candidates[e.size, e.md5].add(e.sha256)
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
            if entry.source in ("local", "phone"):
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
    with fs.lease(path, pinned=pinned, phone_read=entry.source == "phone") as stream:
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
        file_type="all",
        sha256_only=False,
        phone: Storage | None = None,
        collect_phone: bool = False,
        jobs="auto",
        cache=False,
        progress=None,
    ):
        if jobs != "auto" and (type(jobs) is not int or jobs not in media.MANUAL_JOBS):
            raise ValueError("Choose auto or between one and four local workers.")
        self.state = state
        self.policy = policy
        self.empty = include_empty
        self.file_type = filetypes.selection(file_type)
        self.types = set(self.file_type.split(","))
        self.sha256_only = sha256_only
        self.phone = phone
        self.collect_phone = collect_phone
        self.jobs = jobs
        self.worker_limit = media.AUTO_LIMIT if jobs == "auto" else jobs
        self.cache = cache
        self.progress = progress
        self._reset()

    def _reset(self):
        self.phone_inventory: dict | None = None
        self.phone_files: list[tuple[int, str]] = []
        self.limits = {}
        self.stats = Counter(
            indexed=0, skipped=0, local=0, drive=0, peers=0, samples=0, hashed=0, hits=0
        )
        self.warnings = []
        self.io_errors: Counter[str] = Counter()
        self.skipped_paths: set[str] = set()

    def _skip(self, path, error):
        code = getattr(error, "winerror", None)
        log.warning("skipped path=%r reason=%r winerror=%s", str(path), error, code)
        self.skipped_paths.add(str(path))
        if isinstance(error, OSError):
            self.io_errors[disk(str(path))] += 1
        self.stats["skipped"] += 1
        if len(self.warnings) < 100:
            self.warnings.append(f"{path}: {error}")

    def _size(self, size: int) -> bool:
        return size >= self.policy.min_size and (size > 0 or self.empty)

    def _accept(self, name):
        return self.file_type == "all" or filetypes.classify(name) in self.types

    def _phone_read(self, path: str | Path) -> bool:
        return self.phone is not None and self.phone.mode == "link" and self.phone.contains(path)

    def _checked(self, path, *, pinned=None):
        return fs.checked(path, pinned=pinned, phone_read=self._phone_read(path))

    def _walk(self, roots, stop=None):
        directories = []
        seen = set()
        for value in roots:
            root = self._checked(value)
            log.debug("inventory root=%r", str(root))
            if self.policy.blocked(root, self.state):
                raise ValueError(f"Excluded scan root: {root}")
            info = root.lstat()
            if stat.S_ISDIR(info.st_mode):
                directories.append(root)
            elif stat.S_ISREG(info.st_mode) and self._size(info.st_size) and self._accept(root.name):
                yield info.st_size, str(root)
        while directories:
            if stop is not None and stop.is_set():
                return
            if self.progress:
                self.progress.checkpoint()
            parent = directories.pop()
            if parent in seen:
                continue
            seen.add(parent)
            log.log(TRACE, "directory path=%r", parent)
            blocked = self.policy.child_filter(parent, self.state)
            try:
                # On Windows the directory listing already contains size and attributes.
                with os.scandir(self._checked(parent)) as items:
                    for index, item in enumerate(items):
                        if stop is not None and stop.is_set():
                            return
                        if self.progress and index % 128 == 0:
                            self.progress.checkpoint()
                        try:
                            info = item.stat(follow_symlinks=False)
                            if fs.unsafe(info):
                                self._skip(item.path, "Link, placeholder or unsafe attributes")
                                continue
                            directory = stat.S_ISDIR(info.st_mode)
                            if not directory and (
                                not self._size(info.st_size) or not self._accept(item.name)
                            ):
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

    def _volumes(self, roots, stop):
        """One walker per volume, with backpressure and a single SQLite writer."""
        volumes = defaultdict(list)
        for root in roots:
            volumes[disk(str(root))].append(root)
        if len(volumes) < 2 or self.jobs == 1:
            yield from self._walk(roots, stop)
            return
        workers = min(len(volumes), self.worker_limit)
        batches: Queue = Queue(maxsize=2 * workers)

        def produce(paths):
            walker = Scanner(
                self.state,
                self.policy,
                include_empty=self.empty,
                file_type=self.file_type,
                phone=self.phone,
                progress=self.progress,
            )
            for batch in batched(walker._walk(paths, stop), 512):
                while not stop.is_set():
                    try:
                        batches.put(batch, timeout=0.1)
                        break
                    except Full:
                        continue
                else:
                    break
            return walker.stats["skipped"], walker.warnings, walker.io_errors, walker.skipped_paths

        log.info("parallel inventory volumes=%s workers=%d", list(volumes), workers)
        with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="Inventory") as pool:
            try:
                futures = [pool.submit(produce, paths) for paths in volumes.values()]
                while not stop.is_set():
                    for future in futures:
                        if future.done() and future.exception() is not None:
                            future.result()
                    if all(f.done() for f in futures) and batches.empty():
                        break
                    try:
                        yield from batches.get(timeout=0.1)
                    except Empty:
                        continue
                for future in futures:
                    skipped, warnings, errors, skipped_paths = future.result()
                    self.stats["skipped"] += skipped
                    self.io_errors.update(errors)
                    self.skipped_paths.update(skipped_paths)
                    self.warnings.extend(warnings[: 100 - len(self.warnings)])
            except BaseException:
                stop.set()
                if self.progress:
                    self.progress.abort_workers()
                raise

    def _inventory(self, roots, stop):
        if not self.progress or not roots:
            yield from self._volumes(roots, stop)
            return
        self.progress.start("Indexing")
        pending: Counter[str] = Counter()
        for size, path in self._volumes(roots, stop):
            key = disk(path)
            pending[key] += 1
            if pending[key] == 128:
                self.progress.advance(key, pending[key])
                pending[key] = 0
            yield size, path
        for key, count in pending.items():
            self.progress.advance(key, count)
        self.progress.finish(stopped=stop.is_set())

    def _metadata(self, rows):
        """Inspect siblings together even when they belong to different size buckets."""
        for batch in batched(rows, 512):
            metadata: dict[str, os.stat_result | Exception] = {}
            for _, siblings in groupby(sorted(name for _, name in batch), key=os.path.dirname):
                for paths in batched(siblings, 128):
                    if self.progress:
                        self.progress.checkpoint()
                    with fs.scan_parents(
                        paths, phone_read=bool(paths) and self._phone_read(paths[0])
                    ) as pinned:
                        for name in paths:
                            try:
                                metadata[name] = self._checked(name, pinned=pinned).lstat()
                            except (OSError, ValueError) as exc:
                                metadata[name] = exc.with_traceback(None)
            for size, name in batch:
                yield size, name, metadata[name]

    def _local(self, db, size, paths):
        visited: set[Path] = set()
        for _, name, st in paths:
            path = Path(name)
            if path in visited:
                if self.progress:
                    self.progress.advance(disk(name))
                continue
            try:
                if isinstance(st, Exception):
                    self._skip(path, st)
                    if self.progress:
                        self.progress.advance(disk(name))
                    continue
                if fs.unsafe(st) or st.st_size != size or not stat.S_ISREG(st.st_mode):
                    raise ValueError("File changed during inventory")
                names = {path}
                covered = True
                if st.st_nlink > 1:
                    if os.name == "nt":
                        names = set(fs.peers(path, phone_read=self._phone_read(path)))
                    else:
                        for (other,) in db.execute("SELECT path FROM files WHERE size=?", (size,)):
                            if os.path.samestat(st, os.lstat(other)):
                                names.add(Path(other))
                    visited.update(names)
                    if len(names) != st.st_nlink or path not in names:
                        raise ValueError("Cannot establish the complete peer set")
                    if any(self.policy.blocked(p, self.state) for p in names):
                        if self.progress:
                            self.progress.advance(disk(name))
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
                    source="phone" if self.phone and self.phone.contains(path) else "local",
                    peers=tuple(sorted(map(str, names))),
                    links=st.st_nlink,
                    protected=protected,
                    covered=covered,
                )
            except (OSError, ValueError) as exc:
                self._skip(path, exc)
                if self.progress:
                    self.progress.advance(disk(name))

    def _candidates(self, db, remote_sizes):
        query = """SELECT files.size,path FROM candidates CROSS JOIN files
                   WHERE files.size=candidates.size ORDER BY candidates.size"""
        for size, paths in groupby(self._metadata(db.execute(query)), key=lambda row: row[0]):
            local = self._local(db, size, paths)
            first = list(islice(local, 2))
            if len(first) > 1 or size in remote_sizes:
                yield from chain(first, local)
            elif first and self.progress:
                self.progress.advance(disk(first[0].path))

    def _remote(self, client, remote, stop):
        meter = self.progress.concurrent() if self.progress else None
        previous = getattr(client, "progress", None)
        client.progress = meter
        try:
            if meter:
                meter.start("Google Drive", unit="records")
            entries = []
            for entry in client.inventory(remote):
                if stop.is_set():
                    return []
                if meter:
                    meter.checkpoint()
                if self.policy.excludes_drive(entry.path):
                    continue
                name = entry.path.partition(":")[2].rsplit("/", 1)[-1]
                if not self._size(entry.size) or not self._accept(name):
                    continue
                if self.policy.exclude_ext and Path(name).suffix.lower() in self.policy.exclude_ext:
                    continue
                if self.policy.protected(entry.path, cloud=True):
                    entry = replace(entry, protected=True)
                entries.append(entry)
            return entries
        except BaseException:
            stop.set()
            raise
        finally:
            client.progress = previous
            if meter:
                meter.finish(stopped=stop.is_set())

    @contextmanager
    def _catalog(self, roots, client, remote):
        stop = threading.Event()
        with ExitStack() as stack:
            pending = None
            evidence = []
            if remote and hasattr(client, "reset_cancellation"):
                stack.callback(client.reset_cancellation)
            if remote and self.progress and hasattr(client, "cancel_inventory"):
                stack.enter_context(self.progress.interruptible(client.cancel_inventory))
            if remote and roots and self.jobs != 1:
                pool = stack.enter_context(ThreadPoolExecutor(max_workers=1, thread_name_prefix="Drive"))
                pending = pool.submit(self._remote, client, remote, stop)
            elif remote:
                evidence = self._remote(client, remote, stop)
            try:
                paths = stack.enter_context(closing(self._inventory(roots, stop)))
                db = stack.enter_context(catalog.inventory(paths, self.state))
                if pending:
                    evidence = pending.result()
            except BaseException:
                stop.set()
                if self.progress:
                    self.progress.abort_workers()
                if pending and not pending.done() and hasattr(client, "cancel_inventory"):
                    client.cancel_inventory()
                raise
            if remote:
                if self.sha256_only:
                    before = len(evidence)
                    evidence[:] = [e for e in evidence if e.sha256]
                    if omitted := before - len(evidence):
                        self.stats["skipped"] += omitted
                        self.warnings.insert(0, f"Drive: skipped {omitted:,} files without SHA-256.")
                self.stats["skipped"] += getattr(client, "skipped", len(client.warnings))
                for warning in client.warnings:
                    log.warning("Drive: %s", warning)
                self.warnings = ([f"Drive: {msg}" for msg in client.warnings] + self.warnings)[:100]
            yield db, evidence

    def _tracked_hash(self, entry, cache, pinned):
        key = disk(entry.path)
        consumed = 0

        def advance(amount):
            nonlocal consumed
            self.progress.checkpoint()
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

    def _lanes(self, batch):
        """Split a bounded window by volume, then assign adjacent names to each reader."""
        volumes = defaultdict(list)
        for entry in batch:
            volumes[disk(entry.path)].append(entry)
        lanes = []
        for volume, files in volumes.items():
            files.sort(key=lambda e: e.path)
            workers = self.jobs
            if workers == "auto":
                workers = media.reader_limit(volume, self.limits)
                if max(e.size for e in files) < 2048:
                    workers = 1
            width = (len(files) + workers - 1) // workers
            lanes.append(batched(files, width))
            log.debug("read volume=%s files=%d workers=%d", volume, len(files), workers)
        # Dispatch one reader from every volume before giving a fast disk extras.
        return [lane for row in zip_longest(*lanes) for lane in row if lane is not None]

    def _process(self, entries, quick, cache, stack, pools, *, full_pass=False):
        def work(chunk):
            results = []
            with fs.scan_parents(
                [entry.path for entry in chunk],
                phone_read=bool(chunk)
                and chunk[0].source == "phone"
                and self._phone_read(chunk[0].path),
            ) as pinned:
                for entry in chunk:
                    if self.progress:
                        self.progress.checkpoint()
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

        def read_lane(lane):
            results = []
            for _, siblings in groupby(lane, key=lambda e: os.path.dirname(e.path)):
                for chunk in batched(siblings, 32):
                    results.extend(work(chunk))
            return results

        for batch in batched(entries, 256):
            lanes = self._lanes(batch)
            limit = self.worker_limit
            if len(lanes) == 1 or limit == 1:
                results = map(read_lane, lanes)
            else:
                if limit not in pools:
                    pools[limit] = stack.enter_context(ThreadPoolExecutor(max_workers=limit))
                results = pools[limit].map(read_lane, lanes)
            # Restore catalog order for deterministic warnings and downstream grouping.
            try:
                completed = {entry.path: value for entry, value in chain.from_iterable(results)}
            except BaseException:
                if self.progress:
                    self.progress.abort_workers()
                raise
            for entry in batch:
                result = completed[entry.path]
                if isinstance(result, Exception):
                    self._skip(entry.path, result)
                else:
                    yield entry, result

    def _full(self, db, remote_sizes, stack, pools):
        for batch in batched(self._candidates(db, remote_sizes), 256):
            sample = []
            for entry in batch:
                if entry.size <= 2 * WINDOW:
                    yield entry
                elif entry.size in remote_sizes:
                    # The remote has no local sample. Include this candidate in the
                    # byte-counted pass even when there is only one local copy.
                    catalog.store(db, "samples", entry, "")
                    if self.progress:
                        self.progress.advance(disk(entry.path))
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
        if remote and self.policy.excludes_drive(remote):
            raise ValueError("The requested Google Drive root is excluded.")
        self.policy.guard_state(self.state)
        log.info("file type=%s", self.file_type)
        log.info(
            "scan started roots=%r remote=%r jobs=%s cache=%s", roots, remote, self.jobs, self.cache
        )
        cache_file = self.state / "hashes.json"
        cache: dict | None = {} if self.cache and roots else None
        if cache is not None and fs.checked(cache_file, missing=True).exists():
            cache = read_json(cache_file)
            if not isinstance(cache, dict):
                raise ValueError("Invalid hash cache.")
        refreshed = {}
        with self._catalog(roots, client, remote) as (db, evidence), ExitStack() as stack:
            if self.phone:
                self.phone_inventory = self.phone.inventory(db, self.progress)
                if self.collect_phone:
                    self.phone_files = self.phone.catalog_files(db)
            self.stats["drive"] = len(evidence)
            remote_sizes = catalog.match_sizes(db, evidence)
            log.debug("local inventory ready shared_sizes=%d", len(remote_sizes))
            pools: dict[int, ThreadPoolExecutor] = {}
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
        if self.progress:
            self.progress.checkpoint()
        self.stats["groups"] = len(groups)
        self.stats["potential"] = sum(g.potential for g in groups)
        if self.io_errors and len(self.warnings) >= 100:
            counts = ", ".join(f"{key} {n:,}" for key, n in sorted(self.io_errors.items()))
            self.warnings = [
                f"Incomplete scan. File system errors by volume: {counts}. "
                "Only the first warnings are shown.",
                *self.warnings[:99],
            ]
        if cache is not None:
            with locked(self.state):
                publish(cache_file, encode(refreshed), replace=True)
        log.info("grouping done stats=%s", dict(self.stats))
        return Scan(groups, dict(self.stats), self.warnings)
