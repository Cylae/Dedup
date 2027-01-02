"""Shared storage policy, strict JSON decoding and durable single-file publication."""

import json
import os
import re
import uuid
from contextlib import contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path

from . import drive
from . import filesystem as fs
from .diagnostics import log

POLICIES = ("local", "drive", "oldest", "newest", "shortest")
VAULT = ".dedup-quarantine"
RESERVED = frozenset(
    {
        VAULT,
        ".dedup",
        "_dedupmaster_quarantine",
        "$recycle.bin",
        "system volume information",
        ".git",
        "node_modules",
        "windows",
        "windows.old",
        "program files",
        "program files (x86)",
        "programdata",
        "appdata",
        "recovery",
        "msocache",
        "perflogs",
        "config.msi",
        "onedrivetemp",
        "$winreagent",
        "$sysreset",
        "found.000",
        "__pycache__",
        ".venv",
    }
)


def reserved_name(name: str) -> bool:
    key = name.casefold()
    return key in RESERVED or ".dedup_bak_" in key or key.startswith(".dedup-tmp-")


def reserved(path: Path) -> bool:
    return any(map(reserved_name, path.parts))


def _unique(items):
    result = {}
    seen = set()
    for key, value in items:
        if key.casefold() in seen:
            raise ValueError(f"Duplicate JSON key: {key!r}")
        result[key] = value
        seen.add(key.casefold())
    return result


def _invalid(token):
    raise ValueError(f"Invalid JSON number: {token}")


def parse(data: bytes):
    try:
        return json.loads(data.decode("utf-8"), object_pairs_hook=_unique, parse_constant=_invalid)
    except RecursionError as exc:
        raise ValueError("JSON nesting is too deep.") from exc


def encode(data, *, pretty=False) -> bytes:
    return json.dumps(
        data,
        sort_keys=True,
        ensure_ascii=False,
        indent=2 if pretty else None,
        separators=None if pretty else (",", ":"),
        allow_nan=False,
    ).encode("utf-8")


def single(path: Path) -> Path:
    path = fs.checked(path)
    if not path.is_file() or path.stat().st_nlink != 1:
        raise ValueError(f"Expected an ordinary single-link file: {path}")
    return path


def read_json(path: Path):
    with fs.lease(single(path)) as stream:
        return parse(stream.read())


def mkdir(path: Path) -> Path:
    path = fs.checked(path, missing=True)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    return fs.checked(path)


def publish(path: Path, content: bytes, *, replace=False):
    """Only application-owned state may be replaced. User reports always need a new name."""
    path = fs.checked(path, missing=True)
    log.debug("publish path=%r bytes=%d replace=%s", str(path), len(content), replace)
    temp = mkdir(path.parent) / f".dedup-tmp-{uuid.uuid4().hex}"
    with temp.open("xb") as stream:
        try:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        except BaseException:
            stream.close()
            temp.unlink()
            raise
    try:
        if replace:
            if path.exists():
                single(path)
            os.replace(temp, path)
        else:
            fs.rename(temp, path)
        log.info("saved path=%r bytes=%d", str(path), len(content))
    finally:
        temp.unlink(missing_ok=True)


def overlap(a: Path, b: Path) -> bool:
    return a.is_relative_to(b) or b.is_relative_to(a)


def remote(value: str) -> bool:
    return bool(re.match(r"^[^:/\\]{2,}:", value))


def local_prefix(path: Path, roots: tuple[str, ...]) -> bool:
    return any(path.is_relative_to(root) for root in roots if not remote(root))


@dataclass(frozen=True, slots=True)
class Policy:
    min_size: int = 1 << 20
    keep: str = "local"
    protect: tuple[str, ...] = ()
    exclude: tuple[str, ...] = ()
    exclude_ext: tuple[str, ...] = ()

    @property
    def local_exclusions(self) -> tuple[str, ...]:
        return tuple(p for p in self.exclude if not remote(p))

    def excludes_drive(self, path: str) -> bool:
        return any(drive.within(path, root) for root in self.exclude if remote(root))

    def blocked_by_exclusion(self, path: Path, state: Path) -> bool:
        return path.is_relative_to(state) or local_prefix(path, self.exclude)

    def blocked(self, path: Path, state: Path) -> bool:
        return (
            reserved(path)
            or self.blocked_by_exclusion(path, state)
            or path.suffix.lower() in self.exclude_ext
        )

    def child_filter(self, parent: Path, state: Path):
        """Only direct children can introduce an exclusion under an admitted parent."""
        roots = (state, *(Path(p) for p in self.exclude if not remote(p)))
        excluded = {p for p in roots if p.parent == parent}

        def blocked(name: str) -> bool:
            if reserved_name(name):
                return True
            if excluded and parent / name in excluded:
                return True
            return bool(self.exclude_ext) and Path(name).suffix.lower() in self.exclude_ext

        return blocked

    def protected(self, path: str, *, cloud=False) -> bool:
        if cloud:
            return any(drive.within(path, p) for p in self.protect if remote(p))
        return local_prefix(Path(path), self.protect)

    def guard_state(self, state: Path):
        if any(overlap(state, Path(p)) for p in self.local_exclusions):
            raise ValueError("State and excluded directories must be separate.")

    def output(self, path: Path, state: Path) -> Path:
        path = fs.checked(path, missing=True)
        if (
            path.is_relative_to(state)
            or VAULT in (p.casefold() for p in path.parts)
            or local_prefix(path, self.exclude)
            or self.protected(str(path))
        ):
            raise ValueError(f"Reserved, protected or excluded output path: {path}")
        return path


def check_quarantine(source: Path, state: Path, policy: Policy):
    vault = fs.checked(source.parent / VAULT, missing=True)
    if (
        overlap(vault, state)
        or policy.protected(str(vault))
        or policy.blocked_by_exclusion(vault, state)
        or (vault.exists() and not vault.is_dir())
    ):
        raise ValueError(f"Unavailable quarantine directory: {vault}")


def policy_from(data: dict, *, saved=False) -> Policy:
    if not isinstance(data, dict) or set(data) != set(asdict(Policy())):
        raise ValueError(
            "Malformed settings. Expected min_size, keep, protect, exclude and exclude_ext."
        )
    if type(data["min_size"]) is not int or not 0 <= data["min_size"] < 2**63:
        raise ValueError("Minimum size must be a nonnegative byte count below 2^63.")
    if data["keep"] not in POLICIES:
        raise ValueError("Unknown survivor policy.")
    result = {}
    for key in ("protect", "exclude", "exclude_ext"):
        values = data[key]
        if not isinstance(values, (tuple, list)):
            raise ValueError(f"{key} must be a list.")
        normalized = set()
        for value in values:
            if not isinstance(value, str) or not value.strip():
                raise ValueError(f"Invalid value for {key}.")
            if key == "exclude_ext":
                if not re.fullmatch(r"\.?[^./\\:\s]+", value):
                    raise ValueError(f"Expected a single extension: {value}")
                value = "." + value.lower().lstrip(".")
            elif remote(value):
                value = drive.normalize(value)
            else:
                if saved and not Path(value).is_absolute():
                    raise ValueError("Saved paths must be absolute.")
                # Naming a protection or exclusion grants no write access.
                value = str(fs.checked(value, missing=True, phone_read=True))
            normalized.add(value)
        result[key] = tuple(sorted(normalized))
    return Policy(data["min_size"], data["keep"], **result)


def combine(base: Policy, changes: dict, *, editing=False) -> Policy:
    values = asdict(base)
    for key, value in changes.items():
        if value is not None:
            if not editing and key in ("protect", "exclude", "exclude_ext"):
                value = (*values[key], *value)
            values[key] = value
    return policy_from(values)


def settings(state: Path) -> Policy:
    path = fs.checked(state / "settings.json", missing=True)
    policy = policy_from(read_json(path), saved=True) if path.exists() else Policy()
    policy.guard_state(state)
    return policy


@contextmanager
def locked(state: Path):
    with fs.writer_lock(mkdir(state)):
        yield settings(state)
