"""Command-line interface. Reading, planning and applying are separate operations."""

import argparse
import sys
from contextlib import nullcontext
from dataclasses import asdict
from pathlib import Path

from . import __version__, audit, drive, execute, plan, reports, trees
from . import filesystem as fs
from .restore import restore
from .scan import Scanner
from .storage import POLICIES, Policy, combine, encode, locked, publish, read_json, settings


def _options(parser):
    parser.add_argument("--min-size", type=int, metavar="BYTES", help="Minimum file size (default 1048576)")
    parser.add_argument("--keep", choices=POLICIES, help="Survivor preference after protection")
    parser.add_argument("--protect", action="append", metavar="PATH", help="Protect a tree (repeatable)")
    parser.add_argument("--exclude", action="append", metavar="PATH", help="Skip a local tree (repeatable)")
    parser.add_argument("--exclude-ext", action="append", metavar="EXT", help="Skip a suffix (repeatable)")


def _workers(parser):
    parser.add_argument("--jobs", type=int, choices=range(1, 5), default=1, help="Hash workers (default 1)")
    parser.add_argument("--timeout", type=int, default=3600, help="Drive listing deadline in seconds")


def parser():
    app = argparse.ArgumentParser(prog="dedup", description="Find, review and safely consolidate duplicate files.",
                                  allow_abbrev=False)
    app.add_argument("--version", action="version", version=f"Dedup {__version__}")
    sub = app.add_subparsers(dest="command", required=True)

    def command(name, help_text, token=None):
        p = sub.add_parser(name, help=help_text, description=help_text, allow_abbrev=False)
        p.add_argument("--state", default=".dedup", help="Private state directory (default ./.dedup)")
        p.add_argument("--json", action="store_true", help="Print the full result as JSON")
        if token:
            p.add_argument("--execute", choices=[token], help="Apply changes instead of previewing")
        return p

    scan = command("scan", "Find duplicate groups without changing the originals")
    compare = command("compare", "Compare five cleanup strategies in one scan")
    preview = command("plan", "Review actions and optionally save an approvable plan")
    for p in (scan, compare, preview):
        p.add_argument("paths", nargs="*", help="Local files or directories")
        p.add_argument("--drive", metavar="REMOTE", help="Configured Drive folder, e.g. gdrive:Photos")
        _options(p)
        _workers(p)
        p.add_argument("--include-empty", action="store_true", help="Include empty files if minimum size is 0")
        p.add_argument("--cache", action="store_true", help="Read and refresh the local digest cache")
        p.add_argument("--report", action="append", default=[], help="New .html, .csv or .json file (repeatable)")
        p.add_argument("--allow-peers", action="store_true", help="Include all in-scope names in quarantine")
    preview.add_argument("--strategy", choices=plan.STRATEGIES, default="quarantine")
    preview.add_argument("--save", metavar="PLAN.json", help="Save exact decisions for apply")
    preview.add_argument("--review", action="store_true", help="Interactively choose copies for each group")

    apply = command("apply", "Rebuild and verify a saved plan. Preview unless the approval is supplied")
    apply.add_argument("file", help="File previously written by plan --save")
    apply.add_argument("--execute", metavar="APPROVAL", help="Approval hash from the reviewed plan")
    _workers(apply)
    command("sessions", "List local recovery journals")
    recover = command("restore", "Verify staged files and preview or execute recovery", "RESTORE")
    recover.add_argument("journal")
    recover.add_argument("--id", action="append", help="Select one operation ID (repeatable)")
    recover.add_argument("--to", help="Vacant alternate file path for a single --id")
    move = command("migrate", "Copy and verify a folder, then quarantine the source", "MIGRATE")
    move.add_argument("source")
    move.add_argument("destination")
    drivefs = command("drivefs", "Inspect DriveFS caches or stage them after sync and shutdown", "PURGE")
    drivefs.add_argument("--root", help="Diagnostic cache root for read-only inspection")
    hardware = command("audit", "Inspect storage capacity and optional hardware telemetry")
    hardware.add_argument("paths", nargs="*")
    hardware.add_argument("--hardware", action="store_true", help="Request Windows hardware inventory")
    hardware.add_argument("--smart", action="store_true", help="Query smartctl for device telemetry")
    hardware.add_argument("--report", action="append", default=[], help="New .txt or .json file (repeatable)")
    config = command("configure", "Preview or save preferences. Saved settings cannot enable execution", "SAVE")
    _options(config)
    config.add_argument("--clear", choices=("protect", "exclude", "exclude-ext"), action="append",
                        default=[], help="Clear a saved list (repeatable)")
    return app


def _changes(args):
    return {key: getattr(args, key) for key in asdict(Policy())}


def _scan(args, state, saved):
    policy = combine(saved, _changes(args))
    remote = drive.normalize(args.drive) if args.drive is not None else None
    roots = sorted({str(fs.checked(p)) for p in args.paths})
    client = drive.Drive(args.timeout, exclude=policy.exclude) if remote else None
    outputs = [policy.output(p, state) for p in args.report]
    save = getattr(args, "save", None)
    if save is not None:
        save = policy.output(save, state)
        if save.suffix.lower() != ".json":
            raise ValueError("Use a .json filename for a saved plan.")
    files = outputs + ([save] if save else [])
    if len(set(files)) != len(files) or any(p.exists() for p in files):
        raise ValueError("Each output needs a distinct new file path.")
    if any(p.suffix.lower() not in (".csv", ".html", ".json") for p in outputs):
        raise ValueError("Choose .csv, .html or .json for reports.")
    scan = Scanner(state, policy, jobs=args.jobs, include_empty=args.include_empty, cache=args.cache).run(
        roots, remote=remote, client=client)
    compare = args.command == "compare" or any(p.suffix.lower() == ".html" for p in outputs)
    data = reports.summary(scan, args.command, allow_peers=args.allow_peers, comparison=compare)
    if args.command == "plan":
        choices = None
        if args.review:
            choices = plan.review(scan.groups, args.strategy, args.allow_peers,
                                  ask=lambda prompt: _ask(prompt), show=lambda line: print(line, file=sys.stderr))
        doc, _ = plan.document(state, roots, remote, policy, args.include_empty, args.strategy,
                               args.allow_peers, choices, scan)
        data["plan"] = doc
        if save:
            data.update(file=str(save), approval=plan.approval(doc))
            publish(save, encode(doc, pretty=True))
    data["reports"] = list(map(str, outputs))
    for output in outputs:
        reports.export(output, data)
    return data


def _ask(prompt):
    print(prompt, end="", file=sys.stderr, flush=True)
    return input()


def dispatch(args):
    state = fs.checked(args.state, missing=True)
    if not state.name or (state.exists() and not state.is_dir()):
        raise ValueError("Choose a dedicated state directory.")
    if getattr(args, "exclude", None):
        combine(Policy(), {"exclude": args.exclude}).guard_state(state)
    cmd = args.command
    live = getattr(args, "execute", None) is not None
    if cmd == "apply":
        data = read_json(fs.checked(args.file))
        digest = plan.approval(data)
        if live and args.execute != digest:
            raise ValueError("Approval does not match this plan.")
    if cmd == "drivefs" and live and args.root is not None:
        raise ValueError("Explicit cache roots are for inspection only.")
    if cmd == "migrate":
        for path in (args.source, args.destination):
            if state.is_relative_to(fs.checked(path, missing=True)):
                raise ValueError("Keep state outside both migration directories.")

    with locked(state) if live else nullcontext(settings(state)) as saved:
        if cmd in ("scan", "compare", "plan"):
            return _scan(args, state, saved)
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
            rows, client, policy = plan.rebuild(data, state, saved, args.timeout, args.jobs)
            if not live:
                return {"file": args.file, "plan": data, "approval": digest}
            return execute.apply(rows, state, policy, client, allow_peers=data["allow_peers"])
        if cmd == "sessions":
            directory = fs.checked(state / "sessions", missing=True)
            return {"journals": sorted(map(str, directory.glob("*.jsonl")), reverse=True)}
        if cmd == "restore":
            return restore(args.journal, state, saved, ids=args.id, alternate=args.to, execute=live)
        if cmd == "migrate":
            return trees.migrate(args.source, args.destination, state, saved, execute=live)
        if cmd == "drivefs":
            return trees.drive_caches(args.root, state, saved, execute=live)
        if cmd == "audit":
            report = audit.audit(args.paths, hardware=args.hardware, smart=args.smart)
            for output in args.report:
                path = saved.output(output, state)
                if path.suffix.lower() not in (".txt", ".json"):
                    raise ValueError("Use .txt or .json for a storage audit.")
                content = audit.to_text(report).encode() if path.suffix.lower() == ".txt" else encode(report, pretty=True)
                publish(path, content)
            return report
    raise ValueError("Unknown command.")


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        data = dispatch(args)
        if not args.json and ("stats" in data or "plan" in data):
            reports.show(data)
        elif not args.json and args.command == "audit":
            print(audit.to_text(data))
        else:
            print(encode(data, pretty=True).decode())
        return 0
    except KeyboardInterrupt:
        print("Interrupted.", file=sys.stderr)
        return 130
    except (ValueError, RuntimeError, OSError, EOFError) as exc:
        print(f"dedup: {exc or 'Missing input.'}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
