"""Command-line interface. Reading, planning and applying are separate operations."""

import argparse
import hashlib
import logging
import os
import sqlite3
import sys
import threading
import webbrowser
from contextlib import ExitStack, nullcontext
from dataclasses import asdict
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from . import (
    __version__,
    audit,
    diagnostics,
    drive,
    execute,
    filetypes,
    journal,
    options,
    phone,
    picker,
    plan,
    progress,
    reports,
    trees,
)
from . import filesystem as fs
from .diagnostics import log
from .picker import choose_folder as _choose_folder
from .restore import restore
from .scan import Scanner, recheck_duplicates
from .storage import POLICIES, Policy, combine, encode, locked, publish, read_json, settings


def _options(parser, *, quick=False):
    parser = parser.add_argument_group("File selection and protection")
    minimum = 0 if quick else 1048576
    parser.add_argument(
        "--min-size",
        type=options.byte_count,
        metavar="SIZE",
        help=f"Minimum bytes or size such as 2MiB (default {minimum} with fresh settings)",
    )
    parser.add_argument("--keep", choices=POLICIES, help="Survivor preference after protection")
    parser.add_argument("--protect", action="append", metavar="PATH", help="Protect a tree (repeatable)")
    parser.add_argument(
        "--exclude",
        action="append",
        metavar="PATH",
        help="Skip a local or Google Drive tree (repeatable)",
    )
    parser.add_argument(
        "--exclude-ext", action="append", metavar="EXT", help="Skip a suffix (repeatable)"
    )


def _workers(parser):
    parser = parser.add_argument_group("Performance and Drive")
    parser.add_argument(
        "--drive-checkers",
        type=int,
        choices=drive.CHECKERS,
        metavar="N",
        default=drive.DEFAULT_CHECKERS,
        help="Parallel rclone listing requests (1 to 16, default %(default)s)",
    )
    parser.add_argument(
        "--drive-tps",
        type=int,
        choices=drive.TPS,
        metavar="N",
        default=drive.DEFAULT_TPS,
        help="Drive listing transactions per second (1 to 20, default %(default)s)",
    )
    parser.add_argument(
        "--jobs",
        type=options.jobs,
        choices=options.JOBS,
        default="auto",
        help="Per-volume detection (up to 8 local workers) or a fixed total. Use 1 for serial inventories",
    )
    parser.add_argument(
        "--timeout",
        type=options.timeout,
        default=3600,
        help="Drive listing deadline in seconds (1 to 86400, default 3600)",
    )


def parser():
    app = argparse.ArgumentParser(
        prog="dedup",
        description="Find, review and safely consolidate duplicate files.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Start here\n  dedup one-click --pick --customize\n  dedup scan . --min-size 1MiB --limit 10\n  dedup plan --help\n\nPreviews leave originals in place. Run dedup COMMAND --help for options.",
        allow_abbrev=False,
    )
    app.add_argument("--version", action="version", version=f"Dedup {__version__}")
    sub = app.add_subparsers(dest="command", required=True, title="Commands", metavar="COMMAND")

    def command(name, help_text, token=None, aliases=()):
        p = sub.add_parser(
            name, help=help_text, description=help_text, allow_abbrev=False, aliases=aliases
        )
        p.set_defaults(command=name)
        p.add_argument("--state", default=".dedup", help="Private state directory (default ./.dedup)")
        p.add_argument("--json", action="store_true", help="Print the full result as JSON")
        p.add_argument(
            "--debug",
            dest="log_level",
            action="store_const",
            const=logging.DEBUG,
            help="Write detailed diagnostics to STATE/logs",
        )
        p.add_argument(
            "--trace",
            dest="log_level",
            action="store_const",
            const=diagnostics.TRACE,
            help="Also log individual file paths and decisions (large, private logs)",
        )
        p.add_argument(
            "--no-log",
            dest="log_level",
            action="store_const",
            const=None,
            help="Disable diagnostic logging, including in One-Click.cmd",
        )
        if token:
            p.add_argument("--execute", choices=[token], help="Apply changes instead of previewing")
        return p

    quick = command(
        "one-click",
        "Compare cleanup strategies, optionally save a preview and open the offline report",
        aliases=("One-click", "One-Click"),
    )
    scope = quick.add_mutually_exclusive_group()
    scope.add_argument("--pick", action="store_true", help="Choose the folder with a dialog")
    scope.add_argument(
        "--choose",
        action="store_true",
        help="Choose Google Drive, local storage or a combined scan",
    )
    scope.add_argument(
        "--all-drives",
        action="store_true",
        help="Scan all eligible Windows drives together. Add --drive for Google Drive",
    )
    quick.add_argument(
        "--no-open", action="store_true", help="Save the report without opening a browser"
    )
    scan = command("scan", "Find duplicate groups without changing the originals")
    for p in (quick, scan):
        source = p.add_mutually_exclusive_group()
        source.add_argument(
            "--phone", metavar="NAME", help="Review a storage view from dedup phones (read-only)"
        )
        source.add_argument(
            "--phone-import",
            metavar="FOLDER",
            help="Review received Bluetooth or Phone Link files (read-only)",
        )
    compare = command("compare", "Compare cleanup strategies in one scan")
    preview = command("plan", "Review actions and optionally save an approvable plan")
    for p in (scan, compare, preview, quick):
        p.add_argument(
            "--type",
            "--file-type",
            dest="file_type",
            default="all",
            type=filetypes.selection,
            metavar="TYPES",
            help="File families, e.g. video,text. Choices: " + ", ".join(filetypes.LABELS),
        )
        p.add_argument("paths", nargs="*", help="Local files or directories")
        p.add_argument("--drive", metavar="REMOTE", help="Configured Drive folder, e.g. gdrive:Photos")
        p.add_argument(
            "--sha256-only",
            action="store_true",
            help="Exclude Drive records without SHA-256 from all matches",
        )
        _options(p, quick=p is quick)
        _workers(p)
        options.add_display(p, details=True)
        p.add_argument(
            "--customize", action="store_true", help="Edit this run's options in a terminal menu"
        )
        p.add_argument(
            "--include-empty", action="store_true", help="Include empty files if minimum size is 0"
        )
        p.add_argument("--cache", action="store_true", help="Read and refresh the local digest cache")
        if p is not quick:
            p.add_argument(
                "--report",
                action="append",
                default=[],
                help="New .html, .csv or .json file (repeatable)",
            )
        p.add_argument(
            "--allow-peers", action="store_true", help="Include all in-scope names in quarantine"
        )
    for p in (quick, preview):
        p.add_argument(
            "--strategy",
            choices=plan.ONE_CLICK_OPTIONS if p is quick else plan.STRATEGIES,
            default=None if p is quick else "quarantine",
            help="Preview method (default ask with --choose, otherwise quarantine)"
            if p is quick
            else "Cleanup method to preview (default quarantine)",
        )
        p.add_argument(
            "--review", action="store_true", help="Choose copies for each group in the terminal"
        )
    preview.add_argument("--save", metavar="PLAN.json", help="Save exact decisions for apply")

    apply = command("apply", "Rebuild and verify a saved plan. Preview unless the approval is supplied")
    apply.add_argument("file", help="File previously written by plan --save")
    apply.add_argument("--execute", metavar="APPROVAL", help="Approval hash from the reviewed plan")
    apply.add_argument(
        "--selection",
        metavar="JSON",
        help="Limit apply to whole groups exported from this plan's HTML report",
    )
    apply.add_argument(
        "--sha256-only",
        action="store_true",
        help="Refuse the selected batch if any pair relies on MD5 alone",
    )
    _workers(apply)
    options.add_display(apply, details=True)
    phones_cmd = command("phones", "List Android storage views available through Windows File Explorer")
    phones_cmd.add_argument(
        "--details",
        action="store_true",
        help="Inspect file counts, sizes, transfer folders and Windows Phone Link status",
    )
    backup_cmd = command(
        "phone-backup",
        "Copy verified phone files not yet present in a local backup folder",
        "BACKUP",
    )
    backup_src = backup_cmd.add_mutually_exclusive_group(required=True)
    backup_src.add_argument("--phone", metavar="NAME", help="Phone Link storage view from dedup phones")
    backup_src.add_argument(
        "--phone-import", metavar="FOLDER", help="Received Bluetooth or Phone Link transfer folder"
    )
    backup_cmd.add_argument("destination", help="Local backup directory on this PC")
    backup_cmd.add_argument(
        "--type",
        "--file-type",
        dest="file_type",
        default="all",
        type=filetypes.selection,
        metavar="TYPES",
        help="File families, e.g. video,image. Choices: " + ", ".join(filetypes.LABELS),
    )
    backup_cmd.add_argument(
        "--min-size",
        type=options.byte_count,
        metavar="SIZE",
        help="Minimum bytes or size such as 2MiB (default 0 with fresh settings)",
    )
    backup_cmd.add_argument(
        "--exclude", action="append", metavar="PATH", help="Skip a local tree (repeatable)"
    )
    backup_cmd.add_argument(
        "--exclude-ext", action="append", metavar="EXT", help="Skip a suffix (repeatable)"
    )
    backup_cmd.add_argument(
        "--include-empty", action="store_true", help="Include empty files if minimum size is 0"
    )
    backup_cmd.add_argument(
        "--jobs",
        type=options.jobs,
        choices=options.JOBS,
        default="auto",
        help="Per-volume detection (up to 8 local workers) or a fixed total. Use 1 for serial inventories",
    )
    options.add_display(backup_cmd, details=True)
    sessions = command("sessions", "List local recovery journals")
    sessions.add_argument(
        "--details",
        action="store_true",
        help="Validate journals and count completed, uncertain and recovery candidate operations",
    )
    recover = command("restore", "Verify staged files and preview or execute recovery", "RESTORE")
    recover.add_argument("journal")
    recover.add_argument("--id", action="append", help="Select one operation ID (repeatable)")
    recover.add_argument("--to", help="Vacant alternate file path for a single --id")
    move = command("migrate", "Copy and verify a folder, then quarantine the source", "MIGRATE")
    move.add_argument("source")
    move.add_argument("destination")
    drivefs = command("drivefs", "Inspect DriveFS caches or stage them after sync and shutdown", "PURGE")
    for p in (recover, move, drivefs):
        options.add_display(p)
    drivefs.add_argument("--root", help="Diagnostic cache root for read-only inspection")
    hardware = command("audit", "Inspect storage capacity and optional hardware telemetry")
    hardware.add_argument("paths", nargs="*")
    hardware.add_argument("--hardware", action="store_true", help="Request Windows hardware inventory")
    hardware.add_argument("--smart", action="store_true", help="Query smartctl for device telemetry")
    hardware.add_argument(
        "--report", action="append", default=[], help="New .txt or .json file (repeatable)"
    )
    config = command(
        "configure", "Preview or save preferences. Saved settings cannot enable execution", "SAVE"
    )
    _options(config)
    config.add_argument(
        "--clear",
        choices=("protect", "exclude", "exclude-ext"),
        action="append",
        default=[],
        help="Clear a saved list (repeatable)",
    )
    return app


def _changes(args):
    return {key: getattr(args, key) for key in asdict(Policy())}


def _one_click_scope(args, state, saved) -> list[str] | None:
    """Resolve the scope once, before customization. None means the user cancelled."""
    mobile = args.phone is not None or args.phone_import is not None
    if args.strategy is None:
        args.strategy = "ask" if args.choose else "quarantine"
        if mobile:
            args.strategy = "report-only"
    if (args.pick or args.choose) and (args.paths or args.drive is not None or mobile):
        raise ValueError("Use either the picker or explicit scan paths.")
    if args.all_drives and args.paths:
        raise ValueError("Use either --all-drives or explicit local paths.")
    if args.choose or args.all_drives:
        policy = combine(saved, _changes(args))
        roots, skipped = fs.local_drives()
        roots = [root for root in roots if not policy.blocked(Path(root), state)]
        if args.choose:

            def profiles():
                return drive.Drive(min(args.timeout, 5), exclude=policy.local_exclusions).profiles()

            choice = picker.choose_scope(roots, profiles, args.file_type, policy.keep, args.sha256_only)
            if choice is None:
                return None
            mode, source, args.file_type, args.keep, args.sha256_only = choice
            if mode in ("phone", "folder-phone", "phone-import"):
                if args.strategy == "ask":
                    args.strategy = "report-only"
                if mode == "phone-import":
                    transfers = phone.discover_transfers()
                    args.phone_import = (
                        _choose_folder(transfers[0]["root"]) if transfers else _choose_folder()
                    )
                    if not args.phone_import:
                        return None
                else:
                    if not source:
                        raise ValueError("Select a phone storage view.")
                    args.phone = source
                    if mode == "folder-phone":
                        folder = _choose_folder()
                        if not folder:
                            return None
                        args.paths = [folder]
                return []
            args.drive = source
            if mode in ("mixed", "drive", "folder-drive") and not args.drive:
                raise ValueError("Select a Google Drive profile for a combined scan.")
            args.pick = mode in ("folder", "folder-drive")
            args.all_drives = mode in ("local", "mixed")
        if args.all_drives:
            if not roots:
                raise ValueError("No eligible local drives found.")
            args.paths = roots
            return skipped
    if args.pick:
        folder = _choose_folder()
        if not folder:
            return None
        args.paths = [folder]
    elif not args.paths and args.drive is None and not mobile:
        args.paths = ["."]
    return []


def _scan(args, state, saved):
    quick = args.command == "one-click"
    skipped_drives = _one_click_scope(args, state, saved) if quick else []
    if skipped_drives is None:
        return {"cancelled": True}
    mobile = None
    if getattr(args, "phone", None) is not None:
        mobile = phone.Storage.select(args.phone)
    elif getattr(args, "phone_import", None) is not None:
        mobile = phone.Storage.received(args.phone_import)
    if mobile:
        if state.is_relative_to(mobile.root):
            raise ValueError("Keep state outside phone storage and transfer folders.")
        args.paths = [*args.paths, str(mobile.root)]
    if quick and args.min_size is None and not (state / "settings.json").exists():
        args.min_size = 0
    if args.customize and not options.customize(args, saved, state, _ask):
        return {"cancelled": True}
    if mobile:
        if args.cache or (quick and (args.strategy != "report-only" or args.review)):
            raise ValueError(
                "Phone reviews are report-only. Remove the cleanup, review or cache option."
            )
        if args.drive is not None:
            args.sha256_only = True
    if quick and args.strategy == "report-only" and args.review:
        raise ValueError("Group review requires a plan. Remove --review or choose another strategy.")
    policy = combine(saved, _changes(args))
    if quick and args.all_drives and args.customize:
        args.paths = [root for root in args.paths if not policy.blocked(Path(root), state)]
        if not args.paths:
            raise ValueError("No eligible local drives remain after exclusions.")
    remote = drive.normalize(args.drive) if args.drive is not None else None
    if getattr(args, "strategy", None) in plan.DRIVE_STRATEGIES:
        if not remote or (
            args.strategy in ("keep-local", "keep-drive", "free-local") and not args.paths
        ):
            raise ValueError("Select Google Drive and, for cross-storage cleanup, local paths.")
    roots = sorted(
        {
            str(
                fs.checked(
                    p,
                    phone_read=mobile is not None
                    and mobile.mode == "link"
                    and mobile.contains(os.path.abspath(p)),
                )
            )
            for p in args.paths
        }
    )
    log.debug(
        "scope roots=%r drive=%r policy=%r jobs=%s cache=%s include_empty=%s allow_peers=%s",
        roots,
        remote,
        policy,
        args.jobs,
        args.cache,
        args.include_empty,
        args.allow_peers,
    )
    if quick:
        stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
        folder = fs.checked(state / "reviews" / f"{stamp}-{uuid4().hex[:8]}", missing=True)
        outputs = [folder / "report.html", folder / "actions.csv"]
        save: Path | None = folder / "plan.json"
    else:
        outputs = [policy.output(p, state) for p in args.report]
        save = getattr(args, "save", None)
        if save is not None:
            save = policy.output(save, state)
            if save.suffix.lower() != ".json":
                raise ValueError("Use a .json filename for a saved plan.")
    files = outputs + ([save] if save else [])
    if mobile and any(mobile.contains(p) for p in files):
        raise ValueError("Save reports outside phone storage and transfer folders.")
    if len(set(files)) != len(files) or any(p.exists() for p in files):
        raise ValueError("Each output needs a distinct new file path.")
    if any(p.suffix.lower() not in (".csv", ".html", ".json") for p in outputs):
        raise ValueError("Choose .csv, .html or .json for reports.")
    with progress.display(args) as meter:
        client = (
            drive.Drive(
                args.timeout,
                exclude=policy.local_exclusions,
                progress=meter,
                checkers=args.drive_checkers,
                tps=args.drive_tps,
            )
            if remote
            else None
        )
        scanner = Scanner(
            state,
            policy,
            jobs=args.jobs,
            include_empty=args.include_empty,
            file_type=args.file_type,
            cache=args.cache,
            sha256_only=args.sha256_only,
            phone=mobile,
            progress=meter,
        )
        scan = scanner.run(roots, remote=remote, client=client)
        if skipped_drives:
            log.warning("skipped drives=%r", skipped_drives)
            scan.stats["skipped"] += len(skipped_drives)
            scan.warnings = (skipped_drives + scan.warnings)[:100]
        compare = args.command == "compare" or any(p.suffix.lower() == ".html" for p in outputs)
        if compare or mobile:
            recheck_duplicates(scan, policy.keep, progress=meter)
        log.info("scan stats=%s comparison=%s", scan.stats, compare)
        data = reports.summary(
            scan,
            args.command,
            allow_peers=args.allow_peers,
            comparison=compare and not mobile,
            progress=meter,
        )
        if mobile and scanner.phone_inventory is not None:
            compared = bool(remote) or any(not mobile.contains(r) for r in roots)
            data["phone"] = mobile.summarize_coverage(
                scanner.phone_inventory, scan.groups, compared=compared
            )
            data["scope"] = {"roots": roots, "drive": remote}
        if meter:
            meter.checkpoint()
        if args.sha256_only:
            data["sha256_only"] = True
        if args.file_type != "all":
            data["file_type"] = args.file_type
    strategy = getattr(args, "strategy", None)
    review = getattr(args, "review", False)
    if strategy == "ask":
        strategy, review = picker.choose_strategy(scan, data["comparison"], policy.keep, review)
    if strategy == "report-only":
        outputs[1] = outputs[1].with_name("matches.csv")
        data["scope"] = {"roots": roots, "drive": remote}
        log.info("report only, no plan requested")
    elif strategy is not None:
        choices = None
        if review:
            choices = plan.review(
                scan.groups,
                strategy,
                args.allow_peers,
                ask=_ask,
                show=lambda line: print(line, file=sys.stderr),
            )
        with progress.display(args) as meter:
            log.info("building plan strategy=%s groups=%d", strategy, len(scan.groups))
            doc, planned = plan.document(
                state,
                roots,
                remote,
                policy,
                args.include_empty,
                strategy,
                args.allow_peers,
                choices,
                scan,
                file_type=args.file_type,
                sha256_only=args.sha256_only,
                progress=meter,
            )
            data["impact"] = plan.impact(planned)
            del planned
            data["plan"] = doc
            log.info("plan actions=%d", len(doc["actions"]))
            if save:
                if meter:
                    meter.start("Saving plan", {"": 1}, "plans")
                log.info("saving plan path=%r", str(save))
                if quick and len(doc["actions"]) >= 10000:
                    # Reuse the canonical bytes for large automatic plans.
                    content = encode(doc)
                    data.update(file=str(save), approval=hashlib.sha256(content).hexdigest())
                    publish(save, content)
                    del content
                else:
                    data.update(file=str(save), approval=plan.approval(doc))
                    publish(save, encode(doc, pretty=True))
                if meter:
                    meter.advance()
    data["reports"] = list(map(str, outputs))
    with progress.display(args) as meter:
        for output in meter.track("Saving", outputs, "reports") if meter and outputs else outputs:
            log.info("export started path=%r", str(output))
            reports.export(output, data)
    return data


def _open_report(path, timeout=5):
    """A stalled OS browser handoff must not hide a completed review."""
    error = []

    def launch():
        try:
            if not webbrowser.open(path.as_uri()):
                error.append("No browser accepted the request.")
        except Exception as exc:
            error.append(str(exc))

    log.info("browser launch path=%r", str(path))
    browser = threading.Thread(target=launch, name="Browser", daemon=True)
    browser.start()
    browser.join(timeout)
    if browser.is_alive():
        error.append(f"No browser response after {timeout}s.")
    if error:
        log.warning("browser launch failed reason=%r", error[0])
        print(f"Report saved. {error[0]} Open {path} manually.", file=sys.stderr)
    else:
        log.info("browser launch accepted")


def _ask(prompt):
    print(prompt, end="", file=sys.stderr, flush=True)
    return input()


def dispatch(args, stack):
    state = fs.checked(args.state, missing=True)
    if getattr(args, "phone_import", None) is not None and state.is_relative_to(
        fs.checked(args.phone_import)
    ):
        raise ValueError("Keep state outside phone transfer folders.")
    if not state.name or (state.exists() and not state.is_dir()):
        raise ValueError("Choose a dedicated state directory.")
    if getattr(args, "exclude", None):
        combine(Policy(), {"exclude": args.exclude}).guard_state(state)
    cmd = args.command
    live = getattr(args, "execute", None) is not None
    if cmd == "apply":
        data = read_json(fs.checked(args.file))
        digest = plan.approval(data)
        selected = None
        if getattr(args, "selection", None) is not None:
            selected, digest = plan.selection(read_json(fs.checked(args.selection)), digest)
        if live and args.execute != digest:
            raise ValueError("Approval does not match this plan.")
    if cmd == "drivefs" and live and args.root is not None:
        raise ValueError("Explicit cache roots are for inspection only.")
    if cmd == "migrate":
        for path in (args.source, args.destination):
            if state.is_relative_to(fs.checked(path, missing=True)):
                raise ValueError("Keep state outside both migration directories.")

    with locked(state) if live else nullcontext(settings(state)) as saved:
        stack.enter_context(diagnostics.session(state, cmd, args.log_level, live))
        if cmd in ("scan", "compare", "plan", "one-click"):
            return _scan(args, state, saved)
        if cmd == "phones":
            phones_list = phone.discover()
            transfers_list = phone.discover_transfers()
            result: dict = {"phones": phones_list, "transfers": transfers_list}
            if args.details:
                result["host"] = phone.host_status()
                for item in phones_list:
                    try:
                        item.update(phone.inspect_root(Path(item["root"]), phone_read=True))
                    except (OSError, ValueError) as exc:
                        item["error"] = str(exc)
                for item in transfers_list:
                    try:
                        item.update(phone.inspect_root(Path(item["root"]), phone_read=False))
                    except (OSError, ValueError) as exc:
                        item["error"] = str(exc)
            return result
        if cmd == "phone-backup":
            mobile = (
                phone.Storage.select(args.phone)
                if args.phone is not None
                else phone.Storage.received(args.phone_import)
            )
            if state.is_relative_to(mobile.root):
                raise ValueError("Keep state outside phone storage and transfer folders.")
            if args.min_size is None and not (state / "settings.json").exists():
                args.min_size = 0
            policy = combine(
                saved,
                {
                    "min_size": args.min_size,
                    "exclude": args.exclude,
                    "exclude_ext": args.exclude_ext,
                },
            )
            with progress.display(args) as meter:
                return phone.backup(
                    mobile,
                    args.destination,
                    state,
                    policy,
                    include_empty=args.include_empty,
                    file_type=args.file_type,
                    jobs=args.jobs,
                    execute=live,
                    progress=meter,
                )
        if cmd == "configure":
            changes = _changes(args)
            for key in args.clear:
                name = key.replace("-", "_")
                if changes[name] is not None:
                    raise ValueError("Cannot clear and replace the same list.")
                changes[name] = ()
            config = combine(saved, changes, editing=True)
            config.guard_state(state)
            if live:
                publish(state / "settings.json", encode(asdict(config), pretty=True), replace=True)
            return {"settings": asdict(config), "dry_run": not live}
        if cmd == "apply":
            with progress.display(args) as meter:
                rows, client, policy = plan.rebuild(
                    data,
                    state,
                    saved,
                    args.timeout,
                    args.jobs,
                    progress=meter,
                    checkers=args.drive_checkers,
                    tps=args.drive_tps,
                )
                if selected is not None:
                    rows = [row for row in rows if row.group in selected]
                    if {row.group for row in rows} != selected:
                        raise ValueError("Selection includes a group with no planned action.")
                if args.sha256_only and any(not (r.survivor.sha256 and r.target.sha256) for r in rows):
                    raise ValueError(
                        "Selected actions rely on MD5. Create a new plan with --sha256-only."
                    )
                if live:
                    result = execute.apply(
                        rows, state, policy, client, allow_peers=data["allow_peers"], progress=meter
                    )
                else:
                    execute.validate(rows, policy, state, data["allow_peers"], client, meter)
                    if selected is not None:
                        data = dict(data, actions=[r for r in data["actions"] if r["group"] in selected])
                    result = {"file": args.file, "plan": data, "approval": digest}
                result["impact"] = plan.impact(rows)
                if args.sha256_only or data.get("sha256_only"):
                    result["sha256_only"] = True
                if selected is not None:
                    result["selection"] = args.selection
                return result
        if cmd == "sessions":
            directory = fs.checked(state / "sessions", missing=True)
            # glob() silently treats inaccessible directories as empty.
            try:
                paths = sorted((p for p in directory.iterdir() if p.match("*.jsonl")), reverse=True)
            except FileNotFoundError:
                paths = []
            result = {"journals": list(map(str, paths))}
            if args.details:
                details = []
                for path in paths:
                    try:
                        summary = journal.session_summary(path)
                    except (OSError, ValueError) as exc:
                        summary = {"error": str(exc)}
                    details.append({"path": str(path), **summary})
                result["details"] = details
            return result
        with progress.display(args) as meter:
            if cmd == "restore":
                return restore(
                    args.journal,
                    state,
                    saved,
                    ids=args.id,
                    alternate=args.to,
                    execute=live,
                    progress=meter,
                )
            if cmd == "migrate":
                return trees.migrate(
                    args.source, args.destination, state, saved, execute=live, progress=meter
                )
            if cmd == "drivefs":
                return trees.drive_caches(args.root, state, saved, execute=live, progress=meter)
        if cmd == "audit":
            outputs = [saved.output(output, state) for output in args.report]
            if len(set(outputs)) != len(outputs) or any(p.exists() for p in outputs):
                raise ValueError("Each audit report needs a distinct new file path.")
            if any(p.suffix.lower() not in (".txt", ".json") for p in outputs):
                raise ValueError("Use .txt or .json for a storage audit.")
            report = audit.audit(args.paths, hardware=args.hardware, smart=args.smart)
            for path in outputs:
                content = (
                    audit.to_text(report).encode()
                    if path.suffix.lower() == ".txt"
                    else encode(report, pretty=True)
                )
                publish(path, content)
            return report
    raise ValueError("Unknown command.")


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        with ExitStack() as stack:
            data = dispatch(args, stack)
            log.info("printing result json=%s cancelled=%s", args.json, data.get("cancelled", False))
            if not args.json and ("stats" in data or "plan" in data):
                reports.show(data, limit=0 if args.summary else args.limit)
            elif not args.json and args.command == "audit":
                print(audit.to_text(data))
            elif not args.json:
                reports.status(
                    data,
                    limit=(0 if args.summary else args.limit)
                    if args.command == "phone-backup"
                    else None,
                )
            else:
                print(encode(data, pretty=True).decode())
            if args.command == "one-click" and not args.no_open and data.get("reports"):
                sys.stdout.flush()
                _open_report(Path(data["reports"][0]))
        if (
            args.command == "one-click"
            and (args.choose or args.strategy == "ask")
            and not args.json
            and not args.no_open
            and data.get("plan", {}).get("actions")
        ):
            approval = picker.confirm_plan(data)
            if approval is None:
                return 0
            if approval != data["approval"]:
                raise ValueError("Approval does not match the original preview.")
            # Start a separate apply session with the same storage and worker settings.
            # Dispatch rereads the file, checks the approval and rebuilds under the writer lock.
            apply_args = argparse.Namespace(**vars(args))
            apply_args.command = "apply"
            apply_args.file = data["file"]
            apply_args.execute = approval
            del data
            with ExitStack() as stack:
                result = dispatch(apply_args, stack)
            reports.status(result)
            picker.show_result(result)
        return 0
    except progress.Stopped as exc:
        print(str(exc), file=sys.stderr)
        return 130
    except KeyboardInterrupt:
        print("Interrupted.", file=sys.stderr)
        return 130
    except (ValueError, RuntimeError, OSError, EOFError, sqlite3.Error) as exc:
        print(f"dedup: {exc or 'Missing input.'}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
