"""Index distinct files, eliminate unequal candidates cheaply and group full digests."""

import hashlib
import os
import re
import stat
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from pathlib import Path

from . import filesystem as fs
from .model import Entry, Group, Scan
from .storage import Policy, encode, locked, publish, read_json

WINDOW = 64 * 1024
BLOCK = 1024 * 1024


def hashes(stream) -> tuple[str, str]:
    sha = hashlib.sha256()
    md5 = hashlib.md5(usedforsecurity=False)
    while block := stream.read(BLOCK):
        sha.update(block)
        md5.update(block)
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


def assert_current(entry: Entry, path: Path):
    st = path.stat(follow_symlinks=False)
    if (
        fs.unsafe(st)
        or not stat.S_ISREG(st.st_mode)
        or st.st_size != entry.size
        or st.st_mtime_ns != entry.mtime_ns
        or fs.identity(path) != entry.identity
    ):
        raise ValueError(f"File changed: {path}")


def _read(entry: Entry, quick: bool, cache: dict | None):
    path = fs.checked(entry.path)
    with fs.lease(path) as stream:
        assert_current(entry, path)
        changed = fs.change_ns(path) if cache is not None and not quick else 0
        key = f"{entry.identity}:{entry.size}:{entry.mtime_ns}:{changed}"
        cached = cache.get(key) if changed else None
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
            value = tuple(cached)
        else:
            cached = None
            value = hashes(stream)
        assert_current(entry, path)
        if changed and changed != fs.change_ns(path):
            raise ValueError(f"File changed during hashing: {path}")
        return value, key if changed else None, bool(cached)


class Scanner:
    def __init__(self, state: Path, policy: Policy, *, include_empty=False, jobs=1, cache=False):
        if not 1 <= jobs <= 4:
            raise ValueError("Choose between one and four hashing workers.")
        self.state = state
        self.policy = policy
        self.empty = include_empty
        self.jobs = jobs
        self.cache = cache
        self.stats = Counter(
            indexed=0, skipped=0, local=0, drive=0, peers=0, samples=0, hashed=0, hits=0
        )
        self.warnings = []

    def _skip(self, path, error):
        self.stats["skipped"] += 1
        if len(self.warnings) < 100:
            self.warnings.append(f"{path}: {error}")

    def _size(self, size: int) -> bool:
        return size >= self.policy.min_size and (size > 0 or self.empty)

    def _walk(self, roots):
        todo = []
        seen = set()
        for value in roots:
            root = fs.checked(value)
            if self.policy.blocked(root, self.state):
                raise ValueError(f"Excluded scan root: {root}")
            todo.append(root)
        while todo:
            path = todo.pop()
            if path in seen or self.policy.blocked(path, self.state):
                continue
            try:
                st = path.stat(follow_symlinks=False)
                if fs.unsafe(st):
                    self._skip(path, "Link, placeholder or unsafe attributes")
                    continue
                if stat.S_ISDIR(st.st_mode):
                    seen.add(path)
                    with os.scandir(fs.checked(path)) as items:
                        todo.extend(Path(item.path) for item in items)
                elif stat.S_ISREG(st.st_mode) and self._size(st.st_size):
                    yield path, st
            except (OSError, ValueError) as exc:
                self._skip(path, exc)

    def _local(self, roots):
        # Collapse overlapping roots and in-scope aliases before enumerating external peers.
        files = defaultdict(dict)
        for path, st in self._walk(roots):
            files[st.st_size][path] = st
        for size, bucket in files.items():
            visited = set()
            for path, st in sorted(bucket.items()):
                try:
                    if path in visited:
                        continue
                    canonical = fs.checked(path)
                    names = {canonical} if st.st_nlink == 1 else set(fs.peers(canonical))
                    if os.name != "nt" and st.st_nlink > 1:
                        names.update(p for p, other in bucket.items() if os.path.samestat(st, other))
                    visited.update(names)
                    if len(names) != st.st_nlink or canonical not in names:
                        raise ValueError("Cannot establish the complete peer set")
                    if any(self.policy.blocked(p, self.state) for p in names):
                        continue
                    protected = any(self.policy.protected(str(p)) for p in names)
                    peer_paths = tuple(sorted(map(str, names)))
                    self.stats["peers"] += len(names) - 1
                    yield Entry(
                        str(canonical),
                        size,
                        st.st_mtime_ns,
                        fs.identity(canonical),
                        peers=peer_paths,
                        links=st.st_nlink,
                        protected=protected,
                        covered=names.issubset(bucket),
                    )
                except (OSError, ValueError) as exc:
                    self._skip(path, exc)

    def _remote(self, client, remote):
        for entry in client.inventory(remote):
            if self._size(entry.size) and Path(entry.path).suffix.lower() not in self.policy.exclude_ext:
                yield replace(entry, protected=self.policy.protected(entry.path, cloud=True))
        for message in client.warnings:
            self._skip("Drive", message)

    def _process(self, entries, quick, cache):
        def work(entry):
            try:
                return entry, _read(entry, quick, cache)
            except (OSError, ValueError) as exc:
                return entry, exc

        with ThreadPoolExecutor(max_workers=self.jobs) as pool:
            # Limit queued futures so a large collection does not create one per file.
            for start in range(0, len(entries), 256):
                for entry, result in pool.map(work, entries[start : start + 256]):
                    if isinstance(result, Exception):
                        self._skip(entry.path, result)
                    else:
                        yield entry, result

    def run(self, roots, *, client=None, remote=None) -> Scan:
        if not roots and not remote:
            raise ValueError("Specify at least one local path or --drive.")
        self.policy.guard_state(self.state)
        buckets = defaultdict(list)
        for e in self._local(roots):
            buckets[e.size].append(e)
            self.stats["local"] += 1
        if remote:
            for e in self._remote(client, remote):
                buckets[e.size].append(e)
                self.stats["drive"] += 1
        self.stats["indexed"] = self.stats["local"] + self.stats["drive"]

        full, sample, evidence = [], [], []
        for size, bucket in buckets.items():
            if len(bucket) < 2:
                continue
            remote_size = any(e.source == "drive" for e in bucket)
            for e in bucket:
                if e.source == "drive":
                    evidence.append(e)
                elif remote_size or size <= 2 * WINDOW:
                    full.append(e)
                else:
                    sample.append(e)
        partial = defaultdict(list)
        for entry, (digest, _, _) in self._process(sample, True, {}):
            self.stats["samples"] += 1
            partial[entry.size, digest].append(entry)
        for matching in partial.values():
            if len(matching) > 1:
                full.extend(matching)

        cache_file = self.state / "hashes.json"
        cache = {} if self.cache else None
        if self.cache and fs.checked(cache_file, missing=True).exists():
            cache = read_json(cache_file)
            if not isinstance(cache, dict):
                raise ValueError("Invalid hash cache.")
        refreshed = {}
        for entry, (digests, key, hit) in self._process(full, False, cache):
            self.stats["hits" if hit else "hashed"] += 1
            evidence.append(replace(entry, sha256=digests[0], md5=digests[1]))
            if key:
                refreshed[key] = digests
        groups = group_by_digest(evidence, self.policy.keep)
        self.stats["groups"] = len(groups)
        self.stats["potential"] = sum(g.potential for g in groups)
        if self.cache:
            with locked(self.state):
                publish(cache_file, encode(refreshed), replace=True)
        return Scan(groups, dict(self.stats), self.warnings)
