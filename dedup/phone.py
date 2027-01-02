"""Phone Link views, transfer folder discovery, storage summaries and verified backup."""

import hashlib
import heapq
import os
import re
import shutil
import stat
import sys
from collections import Counter
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from . import filesystem as fs
from . import filetypes, storage
from .journal import Journal
from .model import Group

_MEDIA_ROOTS = frozenset(
    {
        "dcim",
        "pictures",
        "movies",
        "music",
        "podcasts",
        "audiobooks",
        "notifications",
        "ringtones",
        "alarms",
    }
)
_COPY_BLOCK = 1024 * 1024


def discover() -> list[dict[str, str]]:
    """List storage views, without assuming any cached device is still connected."""
    try:
        base = fs.checked(Path.home() / "CrossDevice", phone_read=True)
        devices = sorted(base.iterdir(), key=lambda p: p.name.casefold())
    except FileNotFoundError:
        return []
    result = []
    for device in devices:
        try:
            root = fs.checked(device / "storage", phone_read=True)
            if stat.S_ISDIR(root.lstat().st_mode):
                result.append({"name": device.name, "root": str(root)})
        except (OSError, ValueError):
            continue
    return result


def _bluetooth_exchange_folder() -> Path | None:
    if os.name != "nt":
        return None
    import winreg

    try:
        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Bluetooth"
        ) as key:
            value, kind = winreg.QueryValueEx(key, "ExchangeFolder")
    except OSError:
        return None
    if kind not in (winreg.REG_SZ, winreg.REG_EXPAND_SZ) or not isinstance(value, str):
        return None
    expanded = os.path.expandvars(value.strip())
    if not expanded or not Path(expanded).is_absolute() or re.search(r"%[^%]+%", expanded):
        return None
    return Path(expanded)


def discover_transfers() -> list[dict[str, str]]:
    """Discover existing local Phone Link and Bluetooth incoming transfer folders."""
    home = Path.home()
    candidates: list[tuple[str, Path, str]] = [
        ("Phone Link transfers", home / "Downloads" / "Phone Link", "phone-link")
    ]
    if bt := _bluetooth_exchange_folder():
        candidates.append(("Bluetooth transfers", bt, "bluetooth"))
    candidates.extend(
        [
            ("Bluetooth transfers", home / "Documents" / "Bluetooth Folder", "bluetooth"),
            ("Bluetooth transfers", home / "Downloads" / "Bluetooth", "bluetooth"),
        ]
    )
    seen: set[str] = set()
    result: list[dict[str, str]] = []
    for label, candidate, kind in candidates:
        try:
            root = fs.checked(candidate)
            info = root.lstat()
            if not stat.S_ISDIR(info.st_mode) or fs.unsafe(info):
                continue
        except (OSError, ValueError):
            continue
        key = os.path.normcase(str(root))
        if key in seen:
            continue
        seen.add(key)
        result.append({"name": label, "root": str(root), "kind": kind})
    return result


def host_status() -> dict[str, bool] | None:
    """Report whether Windows Phone Link host processes are active."""
    if sys.platform != "win32":
        return None
    from . import win32

    try:
        active = {name.casefold() for name in win32.process_names()}
    except OSError:
        return None
    return {
        "phone_link": "phoneexperiencehost.exe" in active,
        "cross_device": "crossdeviceservice.exe" in active,
    }


def inspect_root(root: Path, *, phone_read: bool = False) -> dict:
    """Summarize file count, logical bytes, skipped items and newest timestamp."""
    base = fs.checked(root, phone_read=phone_read)
    if not stat.S_ISDIR(base.lstat().st_mode):
        raise NotADirectoryError(str(base))
    files = total_bytes = skipped = 0
    latest_mtime_ns: int | None = None
    seen: set[Path] = set()
    stack = [base]
    while stack:
        parent = stack.pop()
        if parent in seen:
            continue
        seen.add(parent)
        try:
            with os.scandir(fs.checked(parent, phone_read=phone_read)) as items:
                for item in items:
                    if storage.reserved_name(item.name):
                        continue
                    try:
                        info = item.stat(follow_symlinks=False)
                        if fs.unsafe(info):
                            skipped += 1
                            continue
                        if stat.S_ISDIR(info.st_mode):
                            stack.append(Path(item.path))
                        elif stat.S_ISREG(info.st_mode):
                            files += 1
                            total_bytes += info.st_size
                            if latest_mtime_ns is None or info.st_mtime_ns > latest_mtime_ns:
                                latest_mtime_ns = info.st_mtime_ns
                    except (OSError, ValueError):
                        skipped += 1
        except (OSError, ValueError):
            skipped += 1
    latest_iso = (
        datetime.fromtimestamp(latest_mtime_ns // 1_000_000_000, tz=UTC)
        .isoformat()
        .replace("+00:00", "Z")
        if latest_mtime_ns is not None
        else None
    )
    return {
        "files": files,
        "bytes": total_bytes,
        "skipped": skipped,
        "latest_mtime_utc": latest_iso,
    }


def _folder_key(relative_path: str) -> str:
    parts = Path(relative_path).parts
    if len(parts) <= 1:
        return "(root)"
    head = parts[0].casefold()
    if head in _MEDIA_ROOTS and len(parts) >= 3:
        return f"{parts[0]}/{parts[1]}"
    if head == "android" and len(parts) >= 4:
        return f"{parts[0]}/{parts[1]}/{parts[2]}"
    return parts[0]


@dataclass
class Storage:
    root: Path
    name: str
    mode: str

    @classmethod
    def select(cls, name: str) -> "Storage":
        # Match a discovered name. Never interpret user input as a relative path.
        for item in discover():
            if item["name"] == name:
                return cls(Path(item["root"]), name, "link")
        raise ValueError("Phone storage unavailable. Run dedup phones and choose a listed name.")

    @classmethod
    def received(cls, folder: str) -> "Storage":
        root = fs.checked(folder)
        if not root.name or not stat.S_ISDIR(root.lstat().st_mode):
            raise ValueError("Choose a folder of received phone files.")
        return cls(root, root.name, "import")

    def contains(self, path: str | Path) -> bool:
        return Path(path).is_relative_to(self.root)

    def catalog_files(self, db) -> list[tuple[int, str]]:
        """Return every indexed file inside this phone source in path order."""
        prefix = str(self.root) + os.sep
        return list(
            db.execute(
                "SELECT size,path FROM files WHERE substr(path,1,?)=? ORDER BY path",
                (len(prefix), prefix),
            )
        )

    def summarize_coverage(self, inventory: dict, groups: Sequence[Group], *, compared: bool) -> dict:
        """Compute internal duplicates and external backup coverage from verified groups."""
        internal_files = internal_bytes = backed_files = backed_bytes = 0
        for group in groups:
            phone_entries = [e for e in group.entries if e.source == "phone"]
            external_entries = [e for e in group.entries if e.source != "phone"]
            if len(phone_entries) > 1:
                internal_files += len(phone_entries) - 1
                internal_bytes += sum(e.size for e in phone_entries[1:])
            if compared and phone_entries and external_entries:
                for entry in phone_entries:
                    in_phone = sum(1 for p in (entry.peers or (entry.path,)) if self.contains(p)) or 1
                    backed_files += in_phone
                    backed_bytes += entry.size * in_phone
        if compared:
            backed_files = min(inventory["files"], backed_files)
            backed_bytes = min(inventory["bytes"], backed_bytes)
            unbacked_files = inventory["files"] - backed_files
            unbacked_bytes = inventory["bytes"] - backed_bytes
        else:
            backed_files = backed_bytes = unbacked_files = unbacked_bytes = 0
        inventory["coverage"] = {
            "compared": compared,
            "internal_duplicate_files": internal_files,
            "internal_duplicate_bytes": internal_bytes,
            "backed_up_files": backed_files,
            "backed_up_bytes": backed_bytes,
            "unbacked_files": unbacked_files,
            "unbacked_bytes": unbacked_bytes,
        }
        return inventory

    def inventory(self, db, progress) -> dict:
        """Summarize unique catalog paths even when only some have duplicate sizes."""
        prefix = str(self.root) + os.sep
        counts: Counter[str] = Counter()
        sizes: Counter[str] = Counter()
        folder_counts: Counter[str] = Counter()
        folder_sizes: Counter[str] = Counter()
        largest: list[tuple[int, str]] = []
        rows = db.execute("SELECT size,path FROM files WHERE substr(path,1,?)=?", (len(prefix), prefix))
        for index, (size, path) in enumerate(rows):
            if progress and index % 256 == 0:
                progress.checkpoint()
            name = path[len(prefix) :]
            category = filetypes.classify(os.path.basename(name))
            counts[category] += 1
            sizes[category] += size
            folder = _folder_key(name)
            folder_counts[folder] += 1
            folder_sizes[folder] += size
            heapq.heappush(largest, (size, name))
            if len(largest) > 10:
                heapq.heappop(largest)
        result = {
            "name": self.name,
            "mode": self.mode,
            "root": str(self.root),
            "files": counts.total(),
            "bytes": sizes.total(),
            "categories": [
                {"type": key, "files": counts[key], "bytes": size} for key, size in sizes.most_common()
            ],
            "folders": [
                {"path": key, "files": folder_counts[key], "bytes": size}
                for key, size in folder_sizes.most_common(20)
            ],
            "largest": [{"path": path, "bytes": size} for size, path in sorted(largest, reverse=True)],
        }
        return self.summarize_coverage(result, (), compared=False)


def backup(
    mobile: Storage,
    destination: str | Path,
    state: Path,
    policy: storage.Policy,
    *,
    include_empty: bool = False,
    file_type: str = "all",
    jobs: int | str = "auto",
    execute: bool = False,
    progress=None,
) -> dict:
    """Copy verified phone files absent from destination without overwriting or duplicating."""
    from .scan import Scanner

    dest = fs.checked(destination, missing=True)
    if (
        not dest.name
        or (dest.exists() and not dest.is_dir())
        or storage.overlap(dest, mobile.root)
        or storage.overlap(dest, state)
        or state.is_relative_to(mobile.root)
        or storage.reserved(dest)
        or policy.blocked_by_exclusion(dest, state)
    ):
        raise ValueError(f"Choose a dedicated local backup directory outside phone storage: {dest}")
    roots = [str(mobile.root)] + ([str(dest)] if dest.exists() else [])
    scanner = Scanner(
        state,
        policy,
        include_empty=include_empty,
        file_type=file_type,
        phone=mobile,
        jobs=jobs,
        collect_phone=True,
        progress=progress,
    )
    scan = scanner.run(roots)
    if any(Path(p).is_relative_to(dest) for p in scanner.skipped_paths):
        raise ValueError("Backup destination contains unreadable or unsafe files.")

    already_backed_up: set[str] = set()
    duplicate_on_phone: set[str] = set()
    for group in scan.groups:
        has_local = any(e.source == "local" for e in group.entries)
        phone_entries = [e for e in group.entries if e.source == "phone"]
        if has_local:
            for entry in phone_entries:
                already_backed_up.add(entry.path)
                for peer in entry.peers:
                    if mobile.contains(peer):
                        already_backed_up.add(peer)
        elif phone_entries:
            keeper = phone_entries[0].path
            for entry in phone_entries:
                if entry.path != keeper:
                    duplicate_on_phone.add(entry.path)
                for peer in entry.peers:
                    if peer != keeper and mobile.contains(peer):
                        duplicate_on_phone.add(peer)

    phone_read = mobile.mode == "link"
    planned: list[tuple[Path, Path, int]] = []
    seen_identities: set[str] = set()
    seen_targets: set[str] = set()
    backed_files = backed_bytes = dup_files = dup_bytes = copy_bytes = 0
    for size, src_str in scanner.phone_files:
        if src_str in scanner.skipped_paths:
            continue
        if src_str in already_backed_up:
            backed_files += 1
            backed_bytes += size
            continue
        if src_str in duplicate_on_phone:
            dup_files += 1
            dup_bytes += size
            continue
        src = fs.checked(src_str, phone_read=phone_read)
        info = src.lstat()
        if fs.unsafe(info) or not stat.S_ISREG(info.st_mode) or info.st_size != size:
            raise ValueError(f"Phone file changed during backup inspection: {src}")
        ident = fs.stat_identity(info)
        if ident in seen_identities:
            dup_files += 1
            dup_bytes += size
            continue
        seen_identities.add(ident)
        rel = src.relative_to(mobile.root)
        target = fs.checked(dest / rel, missing=True)
        if policy.blocked(target, state):
            raise ValueError(f"Blocked backup destination path: {target}")
        if target.exists():
            raise ValueError(f"Destination path already exists with different content: {target}")
        key = os.path.normcase(str(target))
        if key in seen_targets:
            raise ValueError(f"Case-colliding phone filenames cannot share one Windows path: {target}")
        seen_targets.add(key)
        planned.append((src, target, size))
        copy_bytes += size

    if copy_bytes > 0:
        parent = next(p for p in (dest, *dest.parents) if p.exists())
        if shutil.disk_usage(parent).free < copy_bytes + 100 * 1024**2:
            raise ValueError("Backup destination requires the copy size plus 100 MiB free.")

    journal_path: str | None = None
    if execute and planned:
        with Journal(state) as journal:
            items = progress.track("Backing up", planned, "files") if progress else planned
            for src, target, expected_size in items:
                with fs.lease(src, phone_read=phone_read) as reader:
                    before = src.stat(follow_symlinks=False)
                    if (
                        fs.unsafe(before)
                        or not stat.S_ISREG(before.st_mode)
                        or before.st_size != expected_size
                    ):
                        raise ValueError(f"Phone file changed before copying: {src}")
                    ident = fs.stat_identity(before)
                    temp = storage.mkdir(target.parent) / f".dedup-tmp-{uuid4().hex}"
                    try:
                        digest = hashlib.sha256()
                        written = 0
                        with temp.open("xb") as writer:
                            while chunk := reader.read(_COPY_BLOCK):
                                writer.write(chunk)
                                digest.update(chunk)
                                written += len(chunk)
                            writer.flush()
                            os.fsync(writer.fileno())
                        if written != expected_size:
                            raise ValueError(f"Incomplete copy length for {src}")
                        after = src.stat(follow_symlinks=False)
                        if (after.st_size, after.st_mtime_ns, fs.stat_identity(after)) != (
                            before.st_size,
                            before.st_mtime_ns,
                            ident,
                        ):
                            raise ValueError(f"Phone file changed while copying: {src}")
                        os.utime(temp, ns=(before.st_atime_ns, before.st_mtime_ns))
                        with journal.operation(
                            "backup",
                            src,
                            identity=ident,
                            size=expected_size,
                            digest=digest.hexdigest(),
                            destination=target,
                        ):
                            fs.rename(temp, target)
                    finally:
                        temp.unlink(missing_ok=True)
        journal_path = str(journal.path)

    return {
        "format": "dedup-phone-backup-1",
        "dry_run": not execute,
        "phone": {"name": mobile.name, "mode": mobile.mode, "root": str(mobile.root)},
        "destination": str(dest),
        "copy_files": len(planned),
        "copy_bytes": copy_bytes,
        "already_backed_up_files": backed_files,
        "already_backed_up_bytes": backed_bytes,
        "duplicate_on_phone_files": dup_files,
        "duplicate_on_phone_bytes": dup_bytes,
        "skipped": scan.stats["skipped"],
        "warnings": scan.warnings,
        "files": [
            {"source": str(src), "destination": str(target), "bytes": sz} for src, target, sz in planned
        ],
        "journal": journal_path,
    }
