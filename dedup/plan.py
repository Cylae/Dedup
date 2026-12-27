"""Deterministic planning, explicit interactive choices and saved plan verification."""

import hashlib
import os
from collections import defaultdict
from collections.abc import Iterable, Sequence
from dataclasses import asdict
from itertools import batched, groupby
from pathlib import Path

from . import drive, filetypes
from . import filesystem as fs
from .diagnostics import TRACE, log
from .model import Action, Entry, Group, Scan
from .scan import Scanner
from .storage import Policy, combine, encode, policy_from

BASE_STRATEGIES = ("quarantine", "hardlink", "trash", "smart-quarantine", "smart-trash")
DRIVE_STRATEGIES = ("keep-local", "keep-drive", "drive-duplicates", "clean-drive", "free-local")
STRATEGIES = BASE_STRATEGIES + DRIVE_STRATEGIES
ONE_CLICK_OPTIONS = ("ask", "report-only", *STRATEGIES)


def matches(a: Entry, b: Entry) -> bool:
    if a.size != b.size or a.key == b.key:
        return False
    if a.sha256 and b.sha256:
        return a.sha256 == b.sha256 and not (a.md5 and b.md5 and a.md5 != b.md5)
    return "drive" in (a.source, b.source) and bool(a.md5 and a.md5 == b.md5)


def _eligible(a: Entry, b: Entry) -> bool:
    try:
        return (
            a.source == b.source == "local"
            and not a.protected
            and a.covered
            and b.links == 1
            and fs.linkable(Path(a.path), Path(b.path))
        )
    except (ValueError, OSError) as exc:
        log.debug("link check failed survivor=%r target=%r reason=%r", a.path, b.path, exc)
        return False


def _scope(group: Group, strategy: str) -> tuple[Sequence[Entry], str]:
    """Restrict both automatic and reviewed decisions before choosing a survivor."""
    if strategy not in DRIVE_STRATEGIES:
        return group.entries, strategy
    if group.kind == "local":
        return (), "trash"
    local: list[Entry] = []
    cloud: list[Entry] = []
    for entry in group.entries:
        if entry.sha256 and entry.covered:
            (cloud if entry.source == "drive" else local).append(entry)
    if strategy == "drive-duplicates" or (strategy == "clean-drive" and not local):
        return cloud, "trash"
    if not local or not cloud:
        return (), "trash"
    if strategy == "free-local":
        return cloud + local, "delete"
    if strategy == "keep-drive":
        return cloud + local, "quarantine"
    return local + cloud, "trash"


def actions(
    groups: Sequence[Group],
    strategy: str,
    *,
    allow_peers=False,
    choices=None,
    eligible=_eligible,
    progress=None,
) -> list[Action]:
    if strategy not in STRATEGIES:
        raise ValueError("Unknown cleanup strategy.")
    plan = []
    for group in progress.track("Planning", groups, "groups") if progress else groups:
        members, method = _scope(group, strategy)
        if len(members) < 2:
            continue
        required_source = members[0].source
        if choices is not None:
            choice = choices.get(group.id)
            if choice is None:
                continue
            if not isinstance(choice, dict) or set(choice) != {"keep", "targets"}:
                raise ValueError("Invalid review decision.")
            selected = choice["targets"]
            if not isinstance(selected, list) or not all(isinstance(p, str) for p in selected):
                raise ValueError("Invalid selected targets.")
            by_path = {e.path: e for e in members}
            if (
                not isinstance(choice["keep"], str)
                or choice["keep"] not in by_path
                or len(set(selected)) != len(selected)
                or not set(selected) <= by_path.keys()
                or choice["keep"] in selected
            ):
                raise ValueError("Reviewed paths have changed or conflict.")
            members = [by_path[choice["keep"]], *(by_path[p] for p in selected)]

        batches: Iterable[Sequence[Entry]] = [members]
        if strategy == "hardlink" and choices is None:
            volumes = defaultdict(list)
            for entry in members:
                if (
                    entry.source == "local"
                    and entry.covered
                    and not entry.protected
                    and entry.links < 1023
                ):
                    # stat_identity already captured device:inode. A path can
                    # disappear between strategies. linkable checks live pairs.
                    device = entry.identity.partition(":")[0]
                    volumes[device].append(entry)
            batches = volumes.values()

        for batch in batches:
            survivor = batch[0]
            if strategy in DRIVE_STRATEGIES and survivor.source != required_source:
                raise ValueError("Selected survivor conflicts with the Drive strategy.")
            capacity = 1023 - survivor.links
            for index, target in enumerate(batch[1:]):
                if progress and index % 64 == 0:
                    progress.checkpoint()
                if target.protected or not target.covered or not matches(survivor, target):
                    continue
                if target.source == "drive":
                    if method not in ("trash", "smart-trash"):
                        continue
                    action = "trash"
                elif (
                    strategy in ("hardlink", "smart-quarantine", "smart-trash")
                    and capacity > 0
                    and eligible(survivor, target)
                ):
                    action = "hardlink"
                    capacity -= 1
                elif method == "delete" and target.links == 1 and fs.plain(Path(target.path)):
                    action = "delete"
                elif method in ("quarantine", "smart-quarantine") and (target.links == 1 or allow_peers):
                    action = "quarantine"
                else:
                    continue
                plan.append(Action(group.id, action, target, survivor))
                log.log(
                    TRACE,
                    "strategy=%s action=%s target=%r survivor=%r",
                    strategy,
                    action,
                    target.path,
                    survivor.path,
                )
    return plan


def _link_checks(groups, progress=None):
    paths = []
    for group in groups:
        devices = defaultdict(list)
        for e in group.entries:
            if e.source == "local" and not e.protected and e.covered:
                devices[e.identity.partition(":")[0]].append(e.path)
        for names in devices.values():
            if len(names) > 1:
                paths.extend(names)
    profiles = {}
    for _, siblings in groupby(sorted(paths), key=os.path.dirname):
        for batch in batched(siblings, 128):
            if progress:
                progress.checkpoint()
            with fs.scan_parents(batch) as pinned:
                for name in batch:
                    profiles[name] = fs.link_profile(Path(name), pinned=pinned)

    def eligible(a, b):
        return (
            a.source == b.source == "local"
            and b.links == 1
            and fs.compatible(profiles.get(a.path), profiles.get(b.path))
        )

    return eligible


def compare(groups: list[Group], *, allow_peers=False, progress=None) -> list[dict]:
    strategies = STRATEGIES if any(g.kind != "local" for g in groups) else BASE_STRATEGIES
    result: list[dict] = [
        dict(strategy=s, actions=0, bytes=0, quarantine=0, hardlink=0, trash=0, delete=0)
        for s in strategies
    ]
    if progress:
        progress.start("Comparing", {"": len(groups)}, "groups")
    for batch in batched(groups, 256):
        if progress:
            progress.checkpoint()
        eligible = _link_checks(batch, progress)
        for totals in result:
            rows = actions(batch, totals["strategy"], allow_peers=allow_peers, eligible=eligible)
            totals["actions"] += len(rows)
            for row in rows:
                totals["bytes"] += row.target.size
                totals[row.action] += 1
        if progress:
            progress.advance(amount=len(batch))
    if progress:
        progress.finish()
    for totals in result:
        log.info("comparison=%s", totals)
    return result


def review(groups, strategy, allow_peers, ask=input, show=print):
    """Persist explicit path choices so a re-scan cannot substitute a different target."""
    choices: dict[str, dict] = {}
    for index, group in enumerate(groups, 1):
        entries, _ = _scope(group, strategy)
        if len(entries) < 2:
            continue
        if strategy in DRIVE_STRATEGIES:
            show(f"Keep a {entries[0].source} copy. Only SHA-256 matches are shown.")
        evidence = "sha256" if strategy in DRIVE_STRATEGIES else group.evidence
        show(f"\nGroup {index}/{len(groups)} · {evidence} · {entries[0].size:,} bytes each")
        for n, entry in enumerate(entries, 1):
            flags = ["suggested"] if n == 1 else []
            if entry.protected:
                flags.append("protected")
            if not entry.covered:
                flags.append("external peers")
            show(f"  {n}  {entry.path}  {' '.join(flags)}")
            for peer in entry.peers:
                if peer != entry.path:
                    show(f"       = {peer}")
        while True:
            reply = ask(
                "Keep number, optionally followed by target numbers (Enter skips, q ends): "
            ).strip()
            if not reply:
                break
            if reply.lower() == "q":
                return choices
            try:
                numbers = [int(i) - 1 for i in reply.replace(",", " ").split()]
                if (
                    not numbers
                    or len(numbers) != len(set(numbers))
                    or min(numbers) < 0
                    or max(numbers) >= len(entries)
                ):
                    raise ValueError
            except ValueError:
                show("Use different copy numbers from this group.")
                continue
            if strategy in DRIVE_STRATEGIES and entries[numbers[0]].source != entries[0].source:
                show("Choose a survivor on the required side.")
                continue
            keep = entries[numbers[0]].path
            targets = (
                [entries[n].path for n in numbers[1:]]
                if len(numbers) > 1
                else [e.path for e in entries if e.path != keep]
            )
            decision = {group.id: {"keep": keep, "targets": targets}}
            rows = actions([group], strategy, choices=decision, allow_peers=allow_peers)
            if not rows or (len(numbers) > 1 and len(rows) != len(targets)):
                show("Some requested actions are ineligible. Choose again or skip.")
                continue
            choices.update(decision)
            break
    return choices


def document(
    state: Path,
    roots: list[str],
    remote: str | None,
    policy: Policy,
    include_empty: bool,
    strategy: str,
    allow_peers: bool,
    choices,
    scan: Scan,
    *,
    file_type="all",
    sha256_only=False,
    progress=None,
):
    rows = actions(scan.groups, strategy, choices=choices, allow_peers=allow_peers, progress=progress)
    decisions = progress.track("Preparing", rows, "actions") if progress else rows
    data = {
        "format": "dedup-plan-1",
        "state": str(state),
        "roots": roots,
        "drive": remote,
        "policy": asdict(policy),
        "include_empty": include_empty,
        "strategy": strategy,
        "allow_peers": allow_peers,
        "choices": choices,
        "actions": [asdict(r) for r in decisions],
    }
    if sha256_only:
        data["sha256_only"] = True
    if file_type != "all":
        data["file_type"] = filetypes.selection(file_type)
    return data, rows


def impact(rows: Iterable[Action]) -> dict:
    """Count content once per target, even when it has several hardlink names."""
    totals = {}
    for row in rows:
        if row.action not in totals:
            totals[row.action] = {"actions": 0, "bytes": 0}
        item = totals[row.action]
        item["actions"] += 1
        item["bytes"] += row.target.size
    return totals


def approval(data) -> str:
    return hashlib.sha256(encode(data)).hexdigest()


def selection(data, digest: str) -> tuple[set[str], str]:
    """Bind the requested group IDs to one exact plan, independent of display order."""
    if (
        not isinstance(data, dict)
        or set(data) != {"format", "plan", "groups"}
        or data["format"] != "dedup-selection-1"
        or data["plan"] != digest
        or not isinstance(data["groups"], list)
        or not data["groups"]
        or not all(isinstance(key, str) and key for key in data["groups"])
    ):
        raise ValueError("Expected a nonempty selection exported from this saved plan.")
    keys = set(data["groups"])
    if len(keys) != len(data["groups"]):
        raise ValueError("Repeated group in the selection.")
    return keys, approval(dict(data, groups=sorted(keys)))


def rebuild(
    data,
    state: Path,
    saved: Policy,
    timeout: int,
    jobs: int | str,
    *,
    progress=None,
    checkers=drive.DEFAULT_CHECKERS,
    tps=drive.DEFAULT_TPS,
):
    """Use the document only as scan options. Never deserialize rows into executable actions."""
    keys = {
        "format",
        "state",
        "roots",
        "drive",
        "policy",
        "include_empty",
        "strategy",
        "allow_peers",
        "choices",
        "actions",
    }
    if (
        not isinstance(data, dict)
        or set(data) - {"file_type", "sha256_only"} != keys
        or ("sha256_only" in data and data["sha256_only"] is not True)
        or data["format"] != "dedup-plan-1"
        or data["state"] != str(state)
        or not isinstance(data["roots"], list)
        or not all(isinstance(p, str) and Path(p).is_absolute() for p in data["roots"])
        or type(data["include_empty"]) is not bool
        or type(data["allow_peers"]) is not bool
        or data["strategy"] not in STRATEGIES
        or not isinstance(data["actions"], list)
        or (data["choices"] is not None and not isinstance(data["choices"], dict))
    ):
        raise ValueError("Invalid plan format, options or state directory.")
    file_type = filetypes.selection(data.get("file_type", "all"))
    policy = combine(saved, asdict(policy_from(data["policy"], saved=True)))
    remote = drive.normalize(data["drive"]) if data["drive"] is not None else None
    client = (
        drive.Drive(
            timeout, exclude=policy.local_exclusions, progress=progress, checkers=checkers, tps=tps
        )
        if remote
        else None
    )
    scan = Scanner(
        state,
        policy,
        include_empty=data["include_empty"],
        file_type=file_type,
        sha256_only=data.get("sha256_only", False),
        jobs=jobs,
        progress=progress,
    ).run(data["roots"], client=client, remote=remote)
    fresh, rows = document(
        state,
        data["roots"],
        remote,
        policy,
        data["include_empty"],
        data["strategy"],
        data["allow_peers"],
        data["choices"],
        scan,
        file_type=file_type,
        sha256_only=data.get("sha256_only", False),
        progress=progress,
    )
    if encode(fresh) != encode(data):
        raise ValueError("The plan has changed. Review a fresh preview before executing.")
    return rows, client, policy
