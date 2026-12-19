"""Immutable scan evidence. A local entry represents one file, possibly with many names."""

from dataclasses import dataclass


@dataclass(frozen=True, slots=True)
class Entry:
    path: str
    size: int
    mtime_ns: int
    identity: str
    source: str = "local"
    sha256: str = ""
    md5: str = ""
    peers: tuple[str, ...] = ()
    links: int = 1
    protected: bool = False
    covered: bool = True

    @property
    def key(self) -> tuple[str, str]:
        return self.source, self.identity


@dataclass(frozen=True, slots=True)
class Group:
    id: str
    entries: tuple[Entry, ...]
    evidence: str
    kind: str
    potential: int


@dataclass(frozen=True, slots=True)
class Action:
    group: str
    action: str
    target: Entry
    survivor: Entry


@dataclass(slots=True)
class Scan:
    groups: list[Group]
    stats: dict[str, int]
    warnings: list[str]
