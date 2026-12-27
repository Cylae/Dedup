"""Render a self-contained review page without executing any scan data."""

import base64
import gzip
import hashlib
import json
from importlib.resources import files
from itertools import batched, groupby

from .diagnostics import log
from .filetypes import BY_EXTENSION, LABELS

PART_SIZE = 2048


def _digest(template: str, tag: str) -> str:
    body = template.split(f"<{tag}>", 1)[1].split(f"</{tag}>", 1)[0]
    return base64.b64encode(hashlib.sha256(body.encode("utf-8")).digest()).decode("ascii")


def _parts(groups):
    """Bound the amount decoded at once, even for one huge duplicate group."""
    part: list[dict] = []
    count = 0
    for group in groups:
        for entries in batched(group["entries"], PART_SIZE):
            if count + len(entries) > PART_SIZE:
                yield part
                part = []
                count = 0
            part.append(dict(group, entries=entries))
            count += len(entries)
    if part:
        yield part


def _decisions(groups, actions):
    """The planner emits actions in scan order. Keep only the current group's path map."""
    batches = groupby(actions, key=lambda row: row["group"])
    current, rows = next(batches, (None, ()))
    for group in groups:
        if group["id"] != current:
            yield group
            continue
        roles = {}
        for row in rows:
            roles[row["survivor"]["path"]] = "keep"
            roles[row["target"]["path"]] = row["action"]
        entries = [dict(e, decision=roles.get(e["path"], "unchanged")) for e in group["entries"]]
        entries.sort(key=lambda e: e["decision"] != "keep")
        yield dict(group, entries=entries)
        current, rows = next(batches, (None, ()))


def render(data: dict) -> str:
    """Keep large scans below browser string limits and the full plan in its own file."""
    page = files(__package__).joinpath("explorer.html").read_text(encoding="utf-8")
    page = page.replace("@@TYPE_LABELS@@", json.dumps(LABELS))
    page = page.replace("@@EXTENSIONS@@", json.dumps(BY_EXTENSION))
    page = page.replace("@@CSS@@", _digest(page, "style"))
    page = page.replace("@@JS@@", _digest(page, "script"))
    data = data.copy()
    if plan := data.get("plan"):
        data["plan"] = {
            "strategy": plan["strategy"],
            "roots": plan["roots"],
            "drive": plan["drive"],
            "actionCount": len(plan["actions"]),
        }
    groups = data["groups"]
    total = len(groups)
    copies = sum(len(group["entries"]) for group in groups)
    if plan and data.get("command") in ("plan", "one-click"):
        groups = _decisions(groups, plan["actions"])
    log.info("HTML groups=%d copies=%d", total, copies)
    parts = []
    if copies > PART_SIZE:
        data.update(groups=[], packedGroups=total, packedCopies=copies)
        for part in _parts(groups):
            raw = json.dumps(part, separators=(",", ":"), allow_nan=False).encode("ascii")
            chunk = base64.b64encode(gzip.compress(raw, compresslevel=3, mtime=0)).decode("ascii")
            parts.append(f'<script type="application/octet-stream" class="part">{chunk}</script>')
            log.debug("HTML part=%d raw_bytes=%d encoded_bytes=%d", len(parts), len(raw), len(chunk))
    else:
        data["groups"] = list(groups)
    # Even a non-executable JSON script ends at a literal closing script tag.
    payload = json.dumps(data, separators=(",", ":"), allow_nan=False).replace("<", "\\u003c")
    return page.replace("@@PARTS@@", "\n".join(parts)).replace("@@DATA@@", payload)
