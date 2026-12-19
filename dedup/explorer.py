"""Render a self-contained review page without executing any scan data."""

import base64
import hashlib
import json
from importlib.resources import files


def _digest(template: str, tag: str) -> str:
    body = template.split(f"<{tag}>", 1)[1].split(f"</{tag}>", 1)[0]
    return base64.b64encode(hashlib.sha256(body.encode("utf-8")).digest()).decode("ascii")


def render(data: dict) -> str:
    """Embed the scan after sealing the stylesheet and script with CSP hashes."""
    page = files(__package__).joinpath("explorer.html").read_text(encoding="utf-8")
    page = page.replace("@@CSS@@", _digest(page, "style"))
    page = page.replace("@@JS@@", _digest(page, "script"))
    # Even a non-executable JSON script ends at a literal closing script tag.
    payload = json.dumps(data, separators=(",", ":"), allow_nan=False).replace("<", "\\u003c")
    return page.replace("@@DATA@@", payload)
