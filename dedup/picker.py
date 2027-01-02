"""One-click scope and preview dialogs. Import Tk only for interactive launches."""

from collections import Counter
from collections.abc import Callable
from contextlib import contextmanager

from . import phone
from .filetypes import LABELS
from .model import Scan
from .plan import DRIVE_STRATEGIES
from .progress import size

KEEP = {
    "local": "Prefer a local copy",
    "drive": "Prefer Google Drive",
    "oldest": "Oldest modification date",
    "newest": "Newest modification date",
    "shortest": "Shortest path",
}

METHODS = {
    "quarantine": "Quarantine local copies",
    "hardlink": "Link local copies",
    "trash": "Google Drive Trash",
    "smart-quarantine": "Link or quarantine",
    "free-local": "Delete local files · keep Drive",
    "keep-local": "Trash Drive copies backed up locally",
    "keep-drive": "Quarantine local copies backed up on Drive",
    "drive-duplicates": "Trash duplicates within Drive",
    "clean-drive": "Clean Drive (both Trash options)",
    "smart-trash": "Link and use Drive Trash",
}

EFFECTS = {
    "delete": "Permanently removes local files without the Recycle Bin. No undo. Requires an owned Drive copy. Check your backup first.",
    "hardlink": "Hardlinks share all future edits and leave no independent backup.",
    "quarantine": "Quarantine moves local files on the same drive. You can restore them from the journal. Disk space stays in use.",
    "trash": "Drive Trash still uses quota until permanent deletion. Restore via Google Drive.",
}


@contextmanager
def _window():
    try:
        import tkinter as tk
    except ImportError as exc:
        raise ValueError("Install Python with Tk, or pass scan paths on the command line.") from exc
    try:
        window = tk.Tk()
        try:
            window.withdraw()
            yield window
        finally:
            window.destroy()
    except tk.TclError as exc:
        raise ValueError("Picker unavailable. Pass scan paths on the command line.") from exc


def _show(window):
    window.protocol("WM_DELETE_WINDOW", window.quit)
    window.bind("<Escape>", lambda _: window.quit())
    window.deiconify()
    window.lift()
    window.mainloop()


def choose_folder(initial: str | None = None):
    with _window() as window:
        from tkinter.filedialog import askdirectory

        if initial:
            return askdirectory(
                parent=window,
                title="Dedup — choose a folder to review",
                mustexist=True,
                initialdir=initial,
            )
        return askdirectory(parent=window, title="Dedup — choose a folder to review", mustexist=True)


def choose_scope(
    roots: list[str], profiles: Callable[[], list[str]], file_type="all", keep="local", sha256_only=False
) -> tuple[str, str | None, str, str, bool] | None:
    """Look up rclone profiles only when the user selects a Drive scan."""
    with _window() as window:
        from tkinter import BooleanVar, Menu, StringVar, ttk

        window.title("Dedup — One-click")
        window.resizable(False, False)
        panel = ttk.Frame(window, padding=20)
        panel.pack()
        ttk.Label(panel, text="What would you like to scan?", font="TkHeadingFont").pack(anchor="w")
        mode = StringVar(window, "folder")
        strong = BooleanVar(window, sha256_only)
        result = None
        listing = None

        def update(*_):
            nonlocal listing
            mixed = mode.get() in ("mixed", "drive", "folder-drive")
            mobile = mode.get() in ("phone", "folder-phone")
            source = "phone" if mobile else "drive"
            if listing != source:
                listing = source
                profile.configure(values=())
                profile.set("Phone Link storage" if mobile else "Google Drive profile")
            start.configure(
                text="Choose folder…"
                if mode.get() in ("folder", "folder-drive", "folder-phone", "phone-import")
                else "Start scan"
            )
            if (mixed or mobile) and not profile["values"]:
                start.configure(state="disabled")
                profile.set("Looking for storage…")
                window.update_idletasks()
                try:
                    names = [item["name"] for item in phone.discover()] if mobile else profiles()
                    if not names:
                        if mobile:
                            raise ValueError(
                                "Enable your phone in File Explorer or choose received files."
                            )
                        raise ValueError("Configure a Google Drive profile with rclone config first.")
                    profile.configure(values=names)
                    if len(names) == 1:
                        profile.current(0)
                    else:
                        profile.set(
                            "Select a phone storage view" if mobile else "Select a Google Drive profile"
                        )
                    status.configure(text="")
                except (OSError, ValueError) as exc:
                    profile.set("Phone storage unavailable" if mobile else "Google Drive unavailable")
                    status.configure(text=str(exc))
            elif not (mixed or mobile):
                status.configure(text="")
            if mobile and profile["values"]:
                status.configure(text="Windows may show cached files from a previous connection.")
            strict.configure(state="normal" if mixed else "disabled")
            profile.configure(
                state="readonly" if (mixed or mobile) and profile["values"] else "disabled"
            )
            start.configure(
                state="disabled" if (mixed or mobile) and profile.current() < 0 else "normal"
            )

        def accept():
            nonlocal result
            result = (
                mode.get(),
                profile.get()
                if mode.get() in ("mixed", "drive", "folder-drive", "phone", "folder-phone")
                else None,
                ",".join(selected()) or "all",
                tuple(KEEP)[preference.current()],
                strong.get(),
            )
            window.quit()

        for key, label in (
            ("folder", "One folder"),
            ("local", "All local drives"),
            ("mixed", "All local drives + Google Drive"),
            ("folder-drive", "One folder + Google Drive"),
            ("drive", "Google Drive only"),
            ("phone", "Phone Link · report only"),
            ("folder-phone", "One folder + Phone Link · report only"),
            ("phone-import", "Received phone files (Bluetooth) · report only"),
        ):
            button = ttk.Radiobutton(panel, text=label, variable=mode, value=key, command=update)
            if key in ("mixed", "local") and not roots:
                button.state(["disabled"])
            button.pack(anchor="w", pady=(5, 0))
        profile = ttk.Combobox(panel, width=42, state="disabled")
        profile.set("Google Drive profile")
        profile.pack(fill="x", padx=(22, 0), pady=(6, 0))
        profile.bind("<<ComboboxSelected>>", update)
        strict = ttk.Checkbutton(
            panel, text="Only match Drive files with SHA-256", variable=strong, state="disabled"
        )
        strict.pack(anchor="w", padx=(22, 0))
        status = ttk.Label(panel, foreground="#983500", wraplength=350)
        status.pack(anchor="w")
        disks = "Local drives     " + "   ".join(roots) if roots else "No eligible local drives."
        ttk.Label(panel, text=disks, wraplength=350).pack(anchor="w")
        types = {k: BooleanVar(window, k in file_type.split(",")) for k in LABELS if k != "all"}
        choose_types = ttk.Menubutton(panel)
        menu = Menu(choose_types, tearoff=False)
        choose_types.configure(menu=menu)
        choose_types.pack(fill="x", pady=(12, 4))
        selection = ttk.Label(panel, wraplength=350)
        selection.pack(anchor="w")

        def selected():
            return [k for k, value in types.items() if value.get()]

        def refresh():
            keys = selected()
            choose_types.configure(
                text=f"Choose file types ({len(keys)} selected)" if keys else "All file types"
            )
            selection.configure(text=", ".join(LABELS[k] for k in keys))

        def reset():
            for value in types.values():
                value.set(False)
            refresh()

        menu.add_command(label="All file types", command=reset)
        menu.add_separator()
        for key, value in types.items():
            menu.add_checkbutton(label=LABELS[key], variable=value, command=refresh)
        refresh()
        priority = ttk.LabelFrame(panel, text="Which copy should Dedup keep?", padding=8)
        priority.pack(fill="x", pady=8)
        preference = ttk.Combobox(priority, values=tuple(KEEP.values()), state="readonly")
        preference.current(tuple(KEEP).index(keep))
        preference.pack(fill="x")
        ttk.Label(priority, text="Protected copies always take priority.").pack(anchor="w", pady=(4, 0))
        ttk.Label(panel, text="You can review the results before making changes.").pack(
            anchor="w", pady=(4, 16)
        )
        start = ttk.Button(panel, text="Choose folder…", command=accept)
        start.pack(side="right")
        ttk.Button(panel, text="Cancel", command=window.quit).pack(side="right", padx=8)
        _show(window)
        return result


def choose_strategy(scan: Scan, comparison: list[dict], keep: str, review: bool) -> tuple[str, bool]:
    """Offer alternatives from the completed scan. Closing never authorizes a plan."""
    report = ("report-only", False)
    if not scan.groups:
        return report
    weak = sum(g.evidence == "md5" for g in scan.groups)
    cloud_first = sum(g.kind == "mixed" and g.entries[0].source == "drive" for g in scan.groups)
    totals = {row["strategy"]: row for row in comparison}
    suggest_local = totals["quarantine"]["actions"] and not (weak or cloud_first)
    with _window() as window:
        from tkinter import BooleanVar, StringVar, ttk

        window.title("Dedup — Review duplicates")
        window.resizable(False, False)
        panel = ttk.Frame(window, padding=18)
        panel.pack()
        result = report
        method = StringVar(window, "quarantine" if suggest_local else "report-only")
        manual = BooleanVar(window, review)
        stats = scan.stats
        ttk.Label(
            panel,
            text=f"Duplicate groups   {len(scan.groups):,}   ·   Skipped   {stats['skipped']:,}   ·   {KEEP[keep]}",
            font="TkHeadingFont",
        ).pack(anchor="w")
        ttk.Label(
            panel, text="Compare options for the full scan. Saving a preview leaves all copies in place."
        ).pack(anchor="w", pady=(4, 12))
        table = ttk.Frame(panel)
        table.pack(fill="x")
        for i, label in enumerate(
            ("Full scan", "Quarantine", "Hardlinks", "Drive Trash", "Delete local", "Logical size")
        ):
            ttk.Label(table, text=label, font="TkHeadingFont").grid(
                row=0, column=i, sticky="e" if i else "w", padx=6
            )

        def update():
            selected = method.get()
            row = totals.get(selected)
            if not row:
                details = "Save the HTML report and matches.csv without creating an approval plan."
                start.configure(text="Save report")
            else:
                details = " ".join(text for key, text in EFFECTS.items() if row.get(key))
                if not row["actions"]:
                    details = "No eligible actions with the suggested copies."
                if selected in DRIVE_STRATEGIES:
                    details += " SHA-256 matches only. Direction takes priority over keep preference."
                if (cloud_first or selected == "keep-drive") and row["quarantine"]:
                    details += " Quarantine may move the last local copy when Drive is kept."
                start.configure(text="Review groups…" if manual.get() else "Save preview")
            explanation.configure(text=details)
            check.configure(state="normal" if row and not review else "disabled")
            start.configure(
                state="disabled" if row and not row["actions"] and not manual.get() else "normal"
            )

        def accept():
            nonlocal result
            if method.get() != "report-only":
                result = method.get(), manual.get()
            window.quit()

        for i, key in enumerate(("report-only", *totals), 1):
            if key in DRIVE_STRATEGIES and not totals[key]["actions"]:
                continue
            if not stats["drive"] and key in ("trash", "smart-trash"):
                continue
            label = METHODS.get(key, "Report only")
            if key == method.get():
                label += "  (suggested)"
            ttk.Radiobutton(table, text=label, value=key, variable=method, command=update).grid(
                row=i, column=0, sticky="w", padx=6, pady=5
            )
            if key in totals:
                row = totals[key]
                for j, action in enumerate(("quarantine", "hardlink", "trash", "delete"), 1):
                    ttk.Label(table, text=f"{row[action]:,}").grid(row=i, column=j, sticky="e", padx=6)
                ttk.Label(table, text=size(row["bytes"])).grid(row=i, column=5, sticky="e", padx=6)

        window.update_idletasks()
        width = table.winfo_reqwidth()
        explanation = ttk.Label(panel, wraplength=width, justify="left")
        explanation.pack(anchor="w", pady=10)
        if weak:
            ttk.Label(
                panel,
                foreground="#983500",
                wraplength=width,
                text=f"Groups relying on MD5   {weak:,}. Check the contents before approving any changes.",
            ).pack(anchor="w", pady=(0, 6))
        check = ttk.Checkbutton(
            panel,
            text="Choose the copies to keep and target for each group in the terminal",
            variable=manual,
            command=update,
        )
        check.pack(anchor="w")
        buttons = ttk.Frame(panel)
        buttons.pack(fill="x", pady=(16, 0))
        start = ttk.Button(buttons, command=accept)
        start.pack(side="right")
        update()
        _show(window)
        return result


def confirm_plan(data: dict) -> str | None:
    """Review the actual proposed actions, independently of browser filters and bookmarks."""
    rows = data["plan"]["actions"]
    counts = Counter(row["action"] for row in rows)
    if not rows:
        return None
    with _window() as window:
        from tkinter import StringVar, Text, ttk

        window.title("Dedup — Confirm saved plan")
        panel = ttk.Frame(window, padding=16)
        panel.pack(fill="both", expand=True)
        heading = "   ·   ".join(f"{count:,} {key}" for key, count in counts.items())
        if data.get("impact"):
            heading += (
                "   ·   " + size(sum(item["bytes"] for item in data["impact"].values())) + " affected"
            )
        ttk.Label(panel, text=heading, font="TkHeadingFont").pack(anchor="w")
        warnings = [EFFECTS[key] for key in counts]
        if any(r["action"] == "quarantine" and r["survivor"]["source"] == "drive" for r in rows):
            warnings.append("Some groups may lose their last local copy outside quarantine.")
        if any(not (r["target"]["sha256"] and r["survivor"]["sha256"]) for r in rows):
            warnings.append("Some pairs rely on MD5. Check their contents before proceeding.")
        ttk.Label(panel, text=" ".join(warnings), wraplength=680, foreground="#873600").pack(
            anchor="w", pady=6
        )

        navigation = ttk.Frame(panel)
        navigation.pack(fill="x")
        position = ttk.Label(navigation)
        position.pack(side="left")
        body = ttk.Frame(panel)
        body.pack(fill="both", expand=True, pady=8)
        listing = Text(body, height=12, width=86, wrap="char", padx=8, pady=6)
        scroll = ttk.Scrollbar(body, command=listing.yview)
        scroll.pack(side="right", fill="y")
        listing.configure(yscrollcommand=scroll.set)
        listing.pack(fill="both", expand=True)
        offset = 0

        def page(first):
            nonlocal offset
            offset = first
            end = min(first + 20, len(rows))
            position.configure(text=f"Actions {first + 1:,}–{end:,} of {len(rows):,}")
            previous.configure(state="normal" if first else "disabled")
            following.configure(state="normal" if end < len(rows) else "disabled")
            listing.configure(state="normal")
            listing.delete("1.0", "end")
            for n, row in enumerate(rows[first:end], first + 1):
                target = row["target"]
                listing.insert("end", f"{n}. {row['action']}  {target['path']}\n")
                for peer in target["peers"]:
                    if peer != target["path"]:
                        listing.insert("end", f"   Also  {peer}\n")
                listing.insert("end", f"   Keep  {row['survivor']['path']}\n\n")
            listing.configure(state="disabled")
            listing.yview_moveto(0)

        following = ttk.Button(navigation, text="Next", command=lambda: page(offset + 20))
        following.pack(side="right")
        previous = ttk.Button(navigation, text="Previous", command=lambda: page(offset - 20))
        previous.pack(side="right")
        page(0)

        expected = data["approval"]
        approval = StringVar(window)
        result = None

        def confirm():
            nonlocal result
            if approval.get() == expected:
                result = approval.get()
                window.quit()

        ttk.Label(
            panel,
            text="Review every action and back up your files. Expand the saved preview in report.html\n"
            "and paste its approval hash below. Dedup will repeat the scan and verify the whole plan.",
        ).pack(anchor="w")
        ttk.Entry(panel, textvariable=approval).pack(fill="x", pady=8)
        apply_button = ttk.Button(panel, text=f"Recheck and apply ({len(rows):,})", command=confirm)
        apply_button.state(["disabled"])
        trace = approval.trace_add(
            "write",
            lambda *_: apply_button.configure(
                state="normal" if approval.get() == expected else "disabled"
            ),
        )
        apply_button.pack(side="right")
        ttk.Button(panel, text="Keep preview only", command=window.quit).pack(side="right", padx=8)
        _show(window)
        approval.trace_remove("write", trace)
        return result


def show_result(result: dict):
    with _window() as window:
        from tkinter import messagebox

        messagebox.showinfo(
            "Dedup — Completed",
            f"Actions completed   {result['completed']:,}\n\nKeep the recovery journal.\n{result['journal']}",
            parent=window,
        )
