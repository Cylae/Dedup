"""Content-verified directory migration and reversible DriveFS cache staging."""

import hashlib
import os
import shutil
from dataclasses import dataclass
from pathlib import Path

from . import filesystem as fs
from .journal import Journal, staged
from .storage import VAULT, Policy, check_quarantine, encode, mkdir, overlap, remote, reserved


@dataclass(frozen=True)
class Tree:
    identity: str
    digest: str
    files: int
    size: int


def guard_tree_policy(path: Path, state: Path, policy: Policy):
    """A directory move also moves any protected or excluded descendants."""
    if overlap(path, state) or any(
        overlap(path, Path(p)) for p in (*policy.exclude, *policy.protect) if not remote(p)
    ):
        raise ValueError(f"Protected or excluded directory: {path}")


def guard_tree(path: Path, state: Path, policy: Policy, *, cache=False):
    guard_tree_policy(path, state, policy)
    if (
        not path.name
        or (not cache and reserved(path))
        or any(p.casefold() in {VAULT, "_dedupmaster_quarantine"} for p in path.parts)
    ):
        raise ValueError(f"Protected, excluded or reserved directory: {path}")


def _walk(root: Path):
    todo = [root]
    while todo:
        directory = todo.pop()
        if not fs.plain_directory(fs.checked(directory)):
            raise ValueError(f"Cannot safely copy directory metadata: {directory}")
        with os.scandir(directory) as children:
            for child in sorted(children, key=lambda c: c.name):
                path = fs.checked(child.path)
                if path.name.casefold() == VAULT and path.is_dir() and not any(path.iterdir()):
                    continue
                if (
                    path.name.casefold() in {VAULT, "_dedupmaster_quarantine", "$recycle.bin", ".dedup"}
                    or ".dedup_bak_" in path.name.casefold()
                ):
                    raise ValueError(f"Recovery data inside source tree: {path}")
                if path.is_dir():
                    todo.append(path)
                elif path.stat().st_nlink != 1 or not fs.plain(path):
                    raise ValueError(f"Expected a single-link file without extra streams: {path}")
                yield path


def measure(
    root: Path, *, copy_to: Path | None = None, progress=None, exclude_ext: tuple[str, ...] = ()
) -> Tree:
    """Fingerprint every name, type and file body, including zero-length files and empty folders."""
    key = fs.identity(root)
    digest = hashlib.sha256()
    files = size = 0
    for path in _walk(root):
        if progress:
            progress.checkpoint()
        if exclude_ext and path.suffix.lower() in exclude_ext and path.is_file():
            raise ValueError(f"Excluded file inside directory: {path}")
        relative = path.relative_to(root)
        current = copy_to / relative if copy_to else None
        if path.is_dir():
            if current:
                fs.checked(current, missing=True).mkdir()
            record = [relative.as_posix(), "dir"]
        else:
            with fs.lease(path) as source:
                info = os.fstat(source.fileno())
                if info.st_nlink != 1:
                    raise ValueError(f"Link count changed: {path}")
                if current:
                    copied = hashlib.sha256()
                    with fs.checked(current, missing=True).open("xb") as target:
                        while block := source.read(1024 * 1024):
                            target.write(block)
                            copied.update(block)
                        target.flush()
                        os.fsync(target.fileno())
                        if os.path.samestat(info, os.fstat(target.fileno())):
                            raise ValueError("Source and copy share an identity.")
                    shutil.copystat(path, current, follow_symlinks=False)
                    sha = copied.hexdigest()
                else:
                    sha = hashlib.file_digest(source, "sha256").hexdigest()
                record = [relative.as_posix(), "file", info.st_size, sha]
                files += 1
                size += info.st_size
                if progress:
                    progress.advance()
        digest.update(encode(record) + b"\n")
    if fs.identity(root) != key:
        raise ValueError(f"Directory was replaced: {root}")
    return Tree(key, digest.hexdigest(), files, size)


def _stage(source: Path, backup: Path, expected: Tree, *, copied=None, before_move=None):
    mkdir(backup.parent)
    if measure(source) != expected:
        raise ValueError("Directory contents changed before staging.")
    if before_move:
        before_move()
    fs.rename(source, backup)
    try:
        if measure(backup) != expected:
            raise ValueError("Directory changed while moving.")
        if copied is not None:
            destination, verified = copied
            if measure(destination) != verified:
                raise ValueError("Destination changed while staging the source.")
    except BaseException:
        # Another process can move the staged directory and reuse its original name.
        # Never roll a replacement tree into the source location.
        if fs.identity(fs.checked(backup)) != expected.identity:
            raise ValueError(f"Cannot roll back a replaced directory: {backup}") from None
        fs.rename(backup, source)
        raise


def migrate(
    source: Path, destination: Path, state: Path, policy: Policy, *, execute=False, progress=None
):
    source = fs.checked(source)
    destination = fs.checked(destination, missing=True)
    for path in (source, destination):
        guard_tree(path, state, policy)
    if not source.is_dir() or destination.exists() or overlap(source, destination):
        raise ValueError("Choose a source directory and an entirely new, separate destination.")
    check_quarantine(source, state, policy)
    if progress:
        progress.start("Inspecting")
    tree = measure(source, progress=progress, exclude_ext=policy.exclude_ext)
    if progress:
        progress.finish()
    parent = next(p for p in destination.parents if p.exists())
    if shutil.disk_usage(parent).free < tree.size + 100 * 1024**2:
        raise ValueError("Destination requires the source size plus 100 MiB free.")
    result = {
        "source": str(source),
        "destination": str(destination),
        "files": tree.files,
        "bytes": tree.size,
        "sha256": tree.digest,
        "dry_run": not execute,
    }
    if execute:
        with Journal(state) as journal:
            with journal.operation(
                "migrate",
                source,
                identity=tree.identity,
                size=tree.size,
                digest=tree.digest,
                destination=destination,
            ) as op:
                mkdir(destination.parent)
                destination.mkdir()
                destination_key = fs.identity(destination)
                if progress:
                    progress.start("Copying", {"": tree.files})
                copied = measure(
                    source, copy_to=destination, progress=progress, exclude_ext=policy.exclude_ext
                )
                if copied != tree:
                    raise ValueError("Source changed while copying.")
                if progress:
                    progress.start("Verifying", {"": tree.files})
                copy = measure(destination, progress=progress)
                if (
                    copy.identity != destination_key
                    or copy.identity == tree.identity
                    or copy.digest != tree.digest
                ):
                    raise ValueError("Destination verification failed. The source has been retained.")
                if progress:
                    progress.start("Staging", {"": 1}, "folders")
                _stage(source, staged(source, op), tree, copied=(destination, copy))
                if progress:
                    progress.advance()
        result["journal"] = str(journal.path)
    return result


def drive_caches(root, state: Path, policy: Policy, *, execute=False, progress=None):
    from . import drivefs

    if execute and root is not None:
        raise ValueError("An explicit DriveFS root is only for inspection.")
    paths = drivefs.discover() if root is None else drivefs.caches(fs.checked(root))
    result: dict = {"dry_run": not execute, "caches": [], "journal": None}
    for path in progress.track("Inspecting", paths, "caches") if progress else paths:
        guard_tree(path, state, policy, cache=True)
        if execute:
            check_quarantine(path, state, policy)
        count = size = 0
        for item in _walk(path):
            if progress:
                progress.checkpoint()
            if item.is_file():
                count += 1
                size += item.stat().st_size
        result["caches"].append({"path": str(path), "files": count, "bytes": size})
    if paths and execute:
        drivefs.ensure_stopped()
        with Journal(state) as journal:
            for path in progress.track("Staging", paths, "caches") if progress else paths:
                tree = measure(path)
                with journal.operation(
                    "drivefs", path, identity=tree.identity, size=tree.size, digest=tree.digest
                ) as op:
                    _stage(path, staged(path, op), tree, before_move=drivefs.ensure_stopped)
        result["journal"] = str(journal.path)
    return result
