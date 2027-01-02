"""Human-readable terminal previews and machine-readable exports."""

import csv
import io
import json
import sys
from dataclasses import asdict
from pathlib import Path

from . import explorer, terminal
from .model import Scan
from .plan import compare
from .progress import size
from .storage import encode, publish


def sheet(value):
    if isinstance(value, str) and (
        value.startswith(("\t", "\r", "\n")) or value.lstrip().startswith(("=", "+", "-", "@"))
    ):
        return "'" + value
    return value


def _csv(columns, rows):
    output = io.StringIO(newline="")
    writer = csv.writer(output)
    writer.writerow(columns)
    writer.writerows([sheet(v) for v in row] for row in rows)
    return output.getvalue().encode("utf-8")


def export(path: Path, data: dict):
    suffix = path.suffix.lower()
    if suffix == ".html":
        content = explorer.render(data).encode("utf-8")
    elif suffix == ".json":
        content = encode(data, pretty=True)
    elif suffix == ".csv":
        if "plan" in data:
            content = _csv(
                ("group", "action", "target", "keep", "bytes", "links", "target_peers_json"),
                (
                    (
                        r["group"],
                        r["action"],
                        r["target"]["path"],
                        r["survivor"]["path"],
                        r["target"]["size"],
                        r["target"]["links"],
                        json.dumps(r["target"]["peers"], ensure_ascii=False),
                    )
                    for r in data["plan"]["actions"]
                ),
            )
        elif data["command"] == "compare":
            keys: tuple[str, ...] = (
                "strategy",
                "actions",
                "hardlink",
                "quarantine",
                "trash",
                "bytes",
                "delete",
            )
            content = _csv(keys, ([row[k] for k in keys] for row in data["comparison"]))
        else:
            keys = (
                "source",
                "path",
                "size",
                "mtime_ns",
                "identity",
                "links",
                "protected",
                "covered",
                "sha256",
                "md5",
            )
            content = _csv(
                ("group", "kind", "keep", *keys),
                (
                    (g["id"], g["kind"], n == 0, *(e[k] for k in keys))
                    for g in data["groups"]
                    for n, e in enumerate(g["entries"])
                ),
            )
    else:
        raise ValueError("Use .html, .json or .csv for a report.")
    publish(path, content)


def summary(scan: Scan, command: str, *, allow_peers: bool, comparison: bool, progress=None):
    data = {"format": "dedup-report-1", "command": command, **asdict(scan)}
    if comparison:
        data["comparison"] = compare(scan.groups, allow_peers=allow_peers, progress=progress)
    return data


def _count(number, noun):
    return f"{number:,} {noun}{'' if number == 1 else 's'}"


def _visible(rows, limit, label):
    for i, row in enumerate(rows):
        if limit is not None and i >= limit:
            hidden = len(rows) - i
            if hidden == 1:
                label = "strategy" if label == "strategies" else label.removesuffix("s")
            print(f"  {hidden:,} {label} hidden in terminal output")
            break
        yield row


def show(data: dict, *, limit=None):
    if "stats" in data:
        stats = data["stats"]
        title = data["command"].replace("-", " ").title()
        print("\n" + terminal.heading(f"{title}  |  Preview", sys.stdout))
        if "file_type" in data:
            print(f"File types  {data['file_type']}")
        terminal.fields(
            f"{_count(stats['indexed'], 'file')} indexed",
            _count(stats["groups"], "duplicate group"),
            f"{stats['potential']:,} potential bytes",
            f"{stats['skipped']:,} skipped",
        )
        local = "Windows (including phone)" if "phone" in data else "Local"
        terminal.fields(
            f"{local} {stats['local']:,}",
            f"Drive {stats['drive']:,}",
            f"Sampled {stats['samples']:,}",
            f"Hashed {stats['hashed']:,}",
            f"Cache hits {stats['hits']:,}",
        )
        if "phone" in data:
            phone = data["phone"]
            print(f"Phone view  {phone['name']}  ·  {phone['files']:,} files  ·  {size(phone['bytes'])}")
            if phone["mode"] == "link":
                print("Read-only Windows view. Cached files may be incomplete or out of date.")
            else:
                print("Read-only transfer folder. Only files received on this PC are counted.")
            coverage = phone.get("coverage")
            if coverage:
                if coverage["compared"]:
                    print(
                        f"  Backed up on PC/Drive  {coverage['backed_up_files']:,} files  "
                        f"{size(coverage['backed_up_bytes'])}"
                    )
                    print(
                        f"  Only on phone          {coverage['unbacked_files']:,} files  "
                        f"{size(coverage['unbacked_bytes'])}"
                    )
                if coverage["internal_duplicate_files"]:
                    print(
                        f"  Duplicate on phone     {coverage['internal_duplicate_files']:,} files  "
                        f"{size(coverage['internal_duplicate_bytes'])}"
                    )
            for item in phone["categories"]:
                print(f"  {item['type']}  {item['files']:,} files  {size(item['bytes'])}")
            for folder in phone.get("folders", ())[:5]:
                print(f"  folder  {folder['path']}  {folder['files']:,} files  {size(folder['bytes'])}")
        elif stats["potential"] >= 1024:
            print(f"Potential savings  {size(stats['potential'])}")
        for warning in data["warnings"]:
            print(f"Warning  {warning}")
    if data.get("sha256_only"):
        print("Evidence  SHA-256 only")
    if data.get("command") == "scan":
        for group in _visible(data["groups"], limit, "groups"):
            print(f"\n{group['kind']}  {group['evidence']}  {group['potential']:,} potential bytes")
            for index, entry in enumerate(group["entries"]):
                mark = "keep" if not index else "copy"
                flags = "  [protected]" if entry["protected"] else ""
                if entry["links"] > 1:
                    flags += f"  [{entry['links']} links]"
                print(f"  {mark}  {entry['path']}{flags}")
    if data.get("command") == "compare" and limit != 0:
        narrow = sys.stdout.isatty() and terminal.width() < 68
        if not narrow:
            print(
                f"\n{'Strategy':<20} {'Link':>6} {'Quarantine':>12} {'Trash':>7} {'Delete':>7} {'Logical bytes':>16}"
            )
        for row in _visible(data["comparison"], limit, "strategies"):
            if narrow:
                print("\n" + terminal.paint(row["strategy"], "1;36", sys.stdout))
                terminal.fields(
                    f"Link {row['hardlink']:,}",
                    f"Quarantine {row['quarantine']:,}",
                    f"Trash {row['trash']:,}",
                    f"Delete {row.get('delete', 0):,}",
                    f"Logical {size(row['bytes'])}",
                )
                continue
            print(
                f"{row['strategy']:<20} {row['hardlink']:>6} {row['quarantine']:>12} "
                f"{row['trash']:>7} {row.get('delete', 0):>7} {row['bytes']:>16,}"
            )
    if "plan" in data:
        rows = data["plan"]["actions"]
        print(f"\nPreview only  {_count(len(rows), 'action')}")
        _impact(data)
        if "stats" not in data and "file_type" in data["plan"]:
            print(f"File types  {data['plan']['file_type']}")
        if any(row["action"] == "delete" for row in rows):
            print("Warning  Permanent local deletion without Recycle Bin or undo.")
        for row in _visible(rows, limit, "actions"):
            target = row["target"]
            print(f"  {row['action']}  {target['path']}  ({target['size']:,} bytes)")
            for peer in target["peers"]:
                if peer != target["path"]:
                    print(f"       also  {peer}")
            print(f"       keep  {row['survivor']['path']}")
        if "selection" in data:
            print(f"Selected groups only  {data['selection']}")
        if "file" in data:
            print(f"\nPlan      {data['file']}\nApproval  {data['approval']}")
    for report in data.get("reports", ()):
        print(f"Report    {report}")


def _impact(data):
    labels = {
        "trash": "Drive Trash (quota retained)",
        "quarantine": "Quarantine (disk space retained)",
        "hardlink": "Shared local data",
        "delete": "Permanent local deletion",
    }
    for kind, item in data.get("impact", {}).items():
        print(f"  {labels[kind]}  {_count(item['actions'], 'action')}  {size(item['bytes'])} logical")


def status(data, *, limit=None):
    """Keep paths, approval context and recovery IDs visible in text mode."""
    if data.get("cancelled"):
        print("Cancelled. No scan started.")
    elif "settings" in data:
        print("Settings preview" if data["dry_run"] else "Settings saved")
        for key, value in data["settings"].items():
            text = ", ".join(value) or "none" if isinstance(value, (tuple, list)) else str(value)
            print(f"  {key.replace('_', ' ').title():<16} {text}")
    elif "phones" in data:
        print("Phone Link storage views · Windows may retain offline copies")
        host = data.get("host")
        if isinstance(host, dict):
            link_state = "running" if host.get("phone_link") else "not running"
            svc_state = "running" if host.get("cross_device") else "not running"
            print(f"  Windows Phone Link host: {link_state} · CrossDevice service: {svc_state}")
        for device in data["phones"]:
            line = f"  {device['name']}  {device['root']}"
            if "error" in device:
                print(line)
                print(f"    Unavailable  {device['error']}")
                continue
            if "files" in device:
                line += f"  ·  {device['files']:,} files  ·  {size(device['bytes'])}"
                if device.get("latest_mtime_utc"):
                    line += f"  ·  latest {device['latest_mtime_utc']}"
                if device.get("skipped"):
                    line += f"  ·  {device['skipped']:,} skipped"
            print(line)
        if not data["phones"]:
            print("Enable Show mobile device in File Explorer under Windows Mobile devices.")
        transfers = data.get("transfers") or ()
        if transfers:
            print("Detected transfer folders (Bluetooth / Phone Link)")
            for item in transfers:
                line = f"  {item['name']} ({item['kind']})  {item['root']}"
                if "error" in item:
                    print(line)
                    print(f"    Unavailable  {item['error']}")
                    continue
                if "files" in item:
                    line += f"  ·  {item['files']:,} files  ·  {size(item['bytes'])}"
                    if item.get("latest_mtime_utc"):
                        line += f"  ·  latest {item['latest_mtime_utc']}"
                print(line)
    elif data.get("format") == "dedup-phone-backup-1":
        print("Phone backup preview" if data["dry_run"] else "Phone backup complete")
        print(f"  Source             {data['phone']['name']} ({data['phone']['root']})")
        print(f"  Destination        {data['destination']}")
        label = "To copy" if data["dry_run"] else "Copied"
        print(f"  {label:<18} {_count(data['copy_files'], 'file')}  {size(data['copy_bytes'])}")
        print(
            f"  Already backed up  {_count(data['already_backed_up_files'], 'file')}  "
            f"{size(data['already_backed_up_bytes'])}"
        )
        print(
            f"  Duplicate on phone {_count(data['duplicate_on_phone_files'], 'file')}  "
            f"{size(data['duplicate_on_phone_bytes'])}"
        )
        if data["skipped"]:
            print(f"  Skipped            {data['skipped']:,}")
        for warning in data["warnings"]:
            print(f"Warning  {warning}")
        for item in _visible(data["files"], limit, "files"):
            print(f"  copy  {item['source']}  ({item['bytes']:,} bytes)")
            print(f"    to  {item['destination']}")
    elif "journals" in data:
        print(f"Recovery journals  {len(data['journals']):,}")
        if "details" not in data:
            for path in data["journals"]:
                print(f"  {path}")
        else:
            for item in data["details"]:
                print(f"  {item['path']}")
                if "error" in item:
                    print(f"    Cannot validate  {item['error']}")
                    continue
                terminal.fields(
                    f"    Completed {item['completed']:,}",
                    f"Uncertain {item['uncertain']:,}",
                    f"Recovery candidates {item['recovery_candidates']:,}",
                )
                for kind, count in sorted(item["actions"].items()):
                    print(f"    {kind}  {count:,}")
            if data["details"]:
                print("Journal counts only. Preview restore to check availability.")
    elif "items" in data:
        print(f"Recovery items  {len(data['items']):,}")
        for row in data["items"]:
            print(f"  {row['status']:<12} {row['id']}  {row['action']}  {row['source']}")
            if row["phase"] == "intent":
                print("    Original operation uncertain (no completion record).")
            for key in ("staged", "destination", "reason"):
                if key in row:
                    print(f"    {key.title():<12} {row[key]}")
    elif "caches" in data:
        print("DriveFS cache preview" if data["dry_run"] else "DriveFS cache staging complete")
        for item in data["caches"]:
            print(f"  {item['path']}  {item['files']:,} files  {size(item['bytes'])}")
    elif "destination" in data:
        print("Migration preview" if data["dry_run"] else "Migration complete")
        print(f"  From    {data['source']}\n  To      {data['destination']}")
        print(f"  Data    {data['files']:,} files  {size(data['bytes'])}\n  SHA256  {data['sha256']}")
    elif "completed" in data:
        print(f"Completed  {_count(data['completed'], 'action')}")
        if data.get("sha256_only"):
            print("Evidence  SHA-256 only")
        if "selection" in data:
            print(f"Selected groups only  {data['selection']}")
        _impact(data)
    if data.get("journal"):
        print(f"Journal   {data['journal']}")
