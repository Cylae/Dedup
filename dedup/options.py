"""English scan controls shared by the command line and the interactive editor."""

import argparse
import re
import sys
import textwrap
from collections.abc import Callable, Collection
from typing import Any

from . import drive, media, terminal
from . import filesystem as fs
from .filetypes import LABELS, selection
from .storage import POLICIES, combine

MODES = ("auto", "always", "plain", "never")
SCOPES = ("drive", "total")
JOBS = ("auto", *media.MANUAL_JOBS)


def byte_count(value):
    match = re.fullmatch(r"([+-]?[0-9]+)\s*([kmgt]?i?b)?", value.strip(), re.I)
    if not match or (match[2] or "").lower() == "ib":
        raise argparse.ArgumentTypeError("Use an integer byte count or a size such as 256KiB or 2GB.")
    suffix = (match[2] or "B").lower()
    scale = 1024 if "i" in suffix else 1000
    return int(match[1]) * scale ** "bkmgt".index(suffix[0])


def interval(value):
    try:
        seconds = float(value)
        if 0.05 <= seconds <= 60:
            return seconds
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("Choose a refresh interval from 0.05 to 60 seconds.")


def limit(value):
    if not value.isascii() or not value.isdigit():
        raise argparse.ArgumentTypeError("Use a nonnegative integer.")
    return int(value)


def timeout(value):
    seconds = limit(value)
    if 1 <= seconds <= 86400:
        return seconds
    raise argparse.ArgumentTypeError("Choose a timeout from 1 to 86400 seconds.")


def jobs(value):
    if value == "auto":
        return value
    if value in map(str, media.MANUAL_JOBS):
        return int(value)
    raise argparse.ArgumentTypeError("Choose auto, 1, 2, 3 or 4.")


def add_display(parser, *, details=False):
    group = parser.add_argument_group("Terminal display")
    group.add_argument(
        "--no-keys",
        action="store_true",
        help="Disable live shortcuts (P or Space pauses, Q stops, V changes view, H shows help)",
    )
    group.add_argument(
        "--progress",
        choices=MODES,
        default="auto",
        help="Show progress on stderr. Auto detects a terminal and respects --json",
    )
    group.add_argument(
        "--progress-interval",
        type=interval,
        default=0.25,
        metavar="SECONDS",
        help="Minimum time between updates (default 0.25)",
    )
    if details:
        group.add_argument(
            "--progress-scope",
            choices=SCOPES,
            default="drive",
            help="Show the active volume or combined scan progress",
        )
        rows = group.add_mutually_exclusive_group()
        rows.add_argument("--limit", type=limit, metavar="N", help="Print at most N groups or actions")
        rows.add_argument("--summary", action="store_true", help="Hide individual groups and actions")
    else:
        parser.set_defaults(progress_scope="total")


def customize(args, saved, state, ask):
    """Edit this preview only. Preserve saved protections and all execution gates."""

    def out(line):
        print(line, file=sys.stderr, flush=True)

    def toggle(value):
        if value.lower() not in ("yes", "no"):
            raise ValueError("Choose yes or no.")
        return value.lower() == "yes"

    mobile = getattr(args, "phone", None) is not None or getattr(args, "phone_import", None) is not None
    options: list[tuple[str, str, str, Callable[[str], Any]]] = [
        ("min_size", "Minimum size", "bytes, KB, KiB, MB, MiB, GB or GiB", byte_count),
        ("keep", "Keep preference", ", ".join(POLICIES), str),
        ("jobs", "Local workers", "auto, 1, 2, 3 or 4", jobs),
        ("include_empty", "Include empty files", "yes or no, requires minimum 0", toggle),
        *([] if mobile else [("cache", "Refresh hash cache", "yes or no", toggle)]),
        ("protect", "Protect path", "one additional path", str),
        ("exclude", "Exclude path", "one additional path", str),
        ("exclude_ext", "Exclude extension", "one additional extension", str),
        ("progress", "Progress", ", ".join(MODES), str),
        ("progress_scope", "Progress scope", ", ".join(SCOPES), str),
        ("progress_interval", "Refresh seconds", "0.05 to 60", interval),
        ("limit", "Terminal details", "row limit, 0 for summary or all", limit),
    ]
    choices: dict[str, Collection[str | int]] = {
        "keep": POLICIES,
        "progress": MODES,
        "progress_scope": SCOPES,
    }
    if args.command == "one-click":
        options.append(("no_open", "Skip browser", "yes or no", toggle))
    if args.command in ("plan", "one-click") and not mobile:
        from .plan import ONE_CLICK_OPTIONS, STRATEGIES

        strategies = ONE_CLICK_OPTIONS if args.command == "one-click" else STRATEGIES
        options.append(("strategy", "Plan strategy", ", ".join(strategies), str))
        options.append(("review", "Review each group", "yes or no", toggle))
        choices["strategy"] = strategies
    if args.drive is not None:
        options.append(("timeout", "Drive timeout", "1 to 86400 seconds", timeout))
    options.append(("file_type", "File types", ", ".join(LABELS), selection))
    if args.drive is not None:
        options.append(("drive_checkers", "Drive parallel requests", "1 to 16", limit))
        options.append(("drive_tps", "Drive requests/second", "1 to 20", limit))
        options.append(("sha256_only", "Require SHA-256", "yes or no", toggle))
        choices["drive_checkers"] = drive.CHECKERS
        choices["drive_tps"] = drive.TPS
    out("\n" + terminal.heading("Preview settings for this run", sys.stderr))
    if not args.paths and args.drive is None:
        while True:
            path = ask("File or folder to scan (blank to cancel) > ").strip()
            if not path:
                return False
            try:
                args.paths = [str(fs.checked(path))]
                break
            except (OSError, ValueError) as exc:
                out(str(exc))
    scope = "Scope  " + "  ".join([*args.paths, *([args.drive] if args.drive else [])])
    out(
        textwrap.fill(scope, terminal.width(), subsequent_indent="       ")
        if sys.stderr.isatty()
        else scope
    )
    while True:
        columns = terminal.width() if sys.stderr.isatty() else sys.maxsize
        for i, (key, label, _, _) in enumerate(options, 1):
            value = getattr(args, key)
            if key in ("protect", "exclude", "exclude_ext"):
                value = ", ".join([*getattr(saved, key), *(value or [])]) or "none"
            elif key == "limit":
                value = 0 if args.summary else ("all" if value is None else value)
            elif value is None:
                value = getattr(saved, key)
            elif isinstance(value, bool):
                value = "yes" if value else "no"
            prefix = f"  {i:2}  {label:<22} "
            if columns < 48:
                prefix = f"{i:2}  {label}  "
            line = textwrap.fill(prefix + str(value), width=columns, subsequent_indent="    ")
            out(line.replace(f"{i:2}", terminal.paint(f"{i:2}", "1;36", sys.stderr), 1))
        pick = ask("Enter to scan, number to edit, or q to cancel > ").strip().lower()
        if not pick:
            return True
        if pick == "q":
            return False
        if pick not in {str(i) for i in range(1, len(options) + 1)}:
            out("Choose a listed number.")
            continue
        key, label, hint, parse = options[int(pick) - 1]
        raw = ask(f"{label} ({hint}, blank keeps current) > ").strip()
        if not raw:
            continue
        try:
            value = None if key == "limit" and raw == "all" else parse(raw)
            if key in choices and value not in choices[key]:
                raise ValueError(f"Choose from {hint}.")
            if key == "min_size" and not (isinstance(value, int) and 0 <= value < 2**63):
                raise ValueError("Choose a nonnegative byte count below 2^63.")
            if key in ("protect", "exclude", "exclude_ext"):
                value = [*(getattr(args, key) or []), value]
                combine(saved, {key: value}).guard_state(state)
            if key == "limit":
                args.summary = False
            setattr(args, key, value)
        except (OSError, ValueError, argparse.ArgumentTypeError) as exc:
            out(str(exc))
