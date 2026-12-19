"""Human-readable terminal previews and machine-readable exports."""

import csv
import io
import json
from dataclasses import asdict
from pathlib import Path

from . import explorer
from .model import Scan
from .plan import compare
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
            keys = ("strategy", "actions", "hardlink", "quarantine", "trash", "bytes")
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


def summary(scan: Scan, command: str, *, allow_peers: bool, comparison: bool):
    data = {"format": "dedup-report-1", "command": command, **asdict(scan)}
    if comparison:
        data["comparison"] = compare(scan.groups, allow_peers=allow_peers)
    return data


def _count(number, noun):
    return f"{number:,} {noun}{'' if number == 1 else 's'}"


def show(data: dict):
    if "stats" in data:
        stats = data["stats"]
        print(
            f"{_count(stats['indexed'], 'file')} indexed   {_count(stats['groups'], 'duplicate group')}   "
            f"{stats['potential']:,} potential bytes   {stats['skipped']:,} skipped"
        )
        for warning in data["warnings"]:
            print(f"Warning  {warning}")
    if data.get("command") == "scan":
        for group in data["groups"]:
            print(f"\n{group['kind']}  {group['evidence']}  {group['potential']:,} potential bytes")
            for index, entry in enumerate(group["entries"]):
                mark = "keep" if not index else "copy"
                flags = "  [protected]" if entry["protected"] else ""
                if entry["links"] > 1:
                    flags += f"  [{entry['links']} links]"
                print(f"  {mark}  {entry['path']}{flags}")
    if data.get("command") == "compare":
        print(f"\n{'Strategy':<20} {'Link':>6} {'Quarantine':>12} {'Trash':>7} {'Logical bytes':>16}")
        for row in data["comparison"]:
            print(
                f"{row['strategy']:<20} {row['hardlink']:>6} {row['quarantine']:>12} "
                f"{row['trash']:>7} {row['bytes']:>16,}"
            )
    if "plan" in data:
        rows = data["plan"]["actions"]
        print(f"\nPreview only  {_count(len(rows), 'action')}")
        for row in rows:
            target = row["target"]
            print(f"  {row['action']}  {target['path']}  ({target['size']:,} bytes)")
            for peer in target["peers"]:
                if peer != target["path"]:
                    print(f"       also  {peer}")
            print(f"       keep  {row['survivor']['path']}")
        if "file" in data:
            print(f"\nPlan      {data['file']}\nApproval  {data['approval']}")
    for report in data.get("reports", ()):
        print(f"Report    {report}")
