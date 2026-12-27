"""Preview or restore verified local files and directories without overwriting occupants."""

import hashlib
from contextlib import contextmanager, nullcontext
from pathlib import Path

from . import filesystem as fs
from .journal import DIRECTORY, Journal, read, recovery_candidate, staged
from .storage import VAULT, Policy, mkdir, reserved
from .trees import _stage, guard_tree, guard_tree_policy, measure


@contextmanager
def _evidence(path: Path, row: dict, movable: bool, policy: Policy):
    if fs.identity(path) != row["identity"]:
        raise ValueError("Staged identity differs from the journal.")
    if row["action"] in DIRECTORY:
        tree = measure(path, exclude_ext=policy.exclude_ext if row["action"] == "migrate" else ())
        if (tree.digest, tree.size, tree.identity) != (row["digest"], row["size"], row["identity"]):
            raise ValueError("Staged directory differs from the journal.")
        yield tree
    else:
        with fs.lease(path, movable=movable) as stream:
            if (
                path.stat().st_size != row["size"]
                or fs.identity(path) != row["identity"]
                or hashlib.file_digest(stream, "sha256").hexdigest() != row["digest"]
            ):
                raise ValueError("Staged file differs from the journal.")
            yield None


def _inspect(row: dict, state: Path, policy: Policy, alternate, journal):
    source = Path(row["source"])
    result = {
        "id": row["id"],
        "action": row["action"],
        "phase": row["phase"],
        "source": str(source),
        "status": "rejected",
    }
    try:
        if not source.is_absolute() or str(fs.checked(source, missing=True)) != str(source):
            raise ValueError("Expected a canonical absolute original path.")
        if any(part.casefold() == VAULT for part in source.parts):
            raise ValueError("Invalid original location.")
        backup = fs.checked(staged(source, row["id"]), missing=True)
        destination = fs.checked(alternate, missing=True) if alternate is not None else source
        result.update(staged=str(backup), destination=str(destination))
        if (
            policy.blocked_by_exclusion(destination, state)
            or policy.blocked_by_exclusion(backup, state)
            or policy.protected(str(backup))
            or (reserved(destination) and row["action"] != "drivefs")
        ):
            raise ValueError("Reserved, protected or excluded recovery path.")
        if alternate is not None and (row["action"] in DIRECTORY or policy.protected(str(destination))):
            raise ValueError("An alternate path must be an unprotected file location.")
        if row["action"] in DIRECTORY:
            guard_tree(destination, state, policy, cache=row["action"] == "drivefs")
            guard_tree_policy(backup, state, policy)
        elif destination.suffix.lower() in policy.exclude_ext:
            raise ValueError("Excluded recovery extension.")
        if not backup.exists():
            return {**result, "status": "unavailable"}
        if destination.exists():
            return {**result, "status": "collision"}
        if backup.stat().st_dev != next(p for p in destination.parents if p.exists()).stat().st_dev:
            raise ValueError("Recovery needs a destination on the same volume.")
        with _evidence(backup, row, journal is not None, policy) as tree:
            result["status"] = "ready"
            if journal:
                with journal.operation(
                    "restore",
                    backup,
                    destination=destination,
                    size=row["size"],
                    digest=row["digest"],
                    identity=row["identity"],
                ):
                    mkdir(destination.parent)
                    before_move = None
                    if row["action"] == "drivefs":
                        from .drivefs import ensure_stopped

                        before_move = ensure_stopped
                    if tree:
                        _stage(backup, destination, tree, before_move=before_move)
                    else:
                        fs.rename(backup, destination)
                    result["status"] = "restored"
    except (ValueError, OSError) as exc:
        if journal:
            raise
        result.update(status="rejected", reason=str(exc))
    return result


def restore(
    path: Path, state: Path, policy: Policy, *, ids=None, alternate=None, execute=False, progress=None
):
    path = fs.checked(path)
    if path.parent != state / "sessions" or path.suffix != ".jsonl":
        raise ValueError("Choose a journal in the active state's sessions directory.")
    rows = [r for r in reversed(read(path)) if recovery_candidate(r)]
    if ids is not None:
        if not ids or len(set(ids)) != len(ids) or not set(ids) <= {r["id"] for r in rows}:
            raise ValueError("Select unique operation IDs present in the recovery preview.")
        rows = [r for r in rows if r["id"] in ids]
    if alternate is not None and (not ids or len(ids) != 1 or rows[0]["action"] in DIRECTORY):
        raise ValueError("--to needs one explicit file --id.")
    checking = progress.track("Verifying", rows) if progress else rows
    preview = [_inspect(row, state, policy, alternate, None) for row in checking]
    if not execute:
        return {"items": preview, "journal": None}
    if ids and any(r["status"] != "ready" for r in preview):
        raise ValueError("All selected entries must be ready before restoring.")
    ready = [i for i, r in enumerate(preview) if r["status"] == "ready"]
    with Journal(state) if ready else nullcontext() as journal:
        for i in progress.track("Restoring", ready) if progress else ready:
            preview[i] = _inspect(rows[i], state, policy, alternate, journal)
    return {"items": preview, "journal": str(journal.path) if journal else None}
