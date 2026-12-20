"""One-click scope selection. Import Tk only for interactive Windows launches."""

from collections.abc import Callable
from contextlib import contextmanager

from .filetypes import LABELS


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


def choose_folder():
    with _window() as window:
        from tkinter.filedialog import askdirectory

        return askdirectory(parent=window, title="Dedup — choose a folder to review", mustexist=True)


def choose_scope(
    roots: list[str], profiles: Callable[[], list[str]], file_type="all"
) -> tuple[str, str | None, str] | None:
    """Look up rclone profiles only when the user selects the combined scan."""
    with _window() as window:
        from tkinter import BooleanVar, Menu, StringVar, ttk

        window.title("Dedup — One-click")
        window.resizable(False, False)
        panel = ttk.Frame(window, padding=20)
        panel.pack()
        ttk.Label(panel, text="What would you like to scan?", font="TkHeadingFont").pack(anchor="w")
        mode = StringVar(window, "folder")
        result = None

        def update(*_):
            mixed = mode.get() == "mixed"
            start.configure(text="Choose folder…" if mode.get() == "folder" else "Start scan")
            if mixed and not profile["values"]:
                start.configure(state="disabled")
                profile.set("Looking for Google Drive profiles…")
                window.update_idletasks()
                try:
                    names = profiles()
                    if not names:
                        raise ValueError("Configure a Google Drive profile with rclone config first.")
                    profile.configure(values=names)
                    if len(names) == 1:
                        profile.current(0)
                    else:
                        profile.set("Select a Google Drive profile")
                    status.configure(text="")
                except (OSError, ValueError) as exc:
                    profile.set("Google Drive unavailable")
                    status.configure(text=str(exc))
            elif not mixed:
                status.configure(text="")
            profile.configure(state="readonly" if mixed and profile["values"] else "disabled")
            start.configure(state="disabled" if mixed and profile.current() < 0 else "normal")

        def accept():
            nonlocal result
            result = (
                mode.get(),
                profile.get() if mode.get() == "mixed" else None,
                ",".join(selected()) or "all",
            )
            window.quit()

        for key, label in (
            ("folder", "One folder"),
            ("local", "All local drives"),
            ("mixed", "All local drives + Google Drive"),
        ):
            button = ttk.Radiobutton(panel, text=label, variable=mode, value=key, command=update)
            if key != "folder" and not roots:
                button.state(["disabled"])
            button.pack(anchor="w", pady=(10, 0))
        profile = ttk.Combobox(panel, width=42, state="disabled")
        profile.set("Google Drive profile")
        profile.pack(fill="x", padx=(22, 0), pady=(6, 0))
        profile.bind("<<ComboboxSelected>>", update)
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
        ttk.Label(panel, text="One report. Original files stay in place.").pack(anchor="w", pady=(4, 16))
        start = ttk.Button(panel, text="Choose folder…", command=accept)
        start.pack(side="right")
        ttk.Button(panel, text="Cancel", command=window.quit).pack(side="right", padx=8)
        window.protocol("WM_DELETE_WINDOW", window.quit)
        window.bind("<Escape>", lambda _: window.quit())
        window.deiconify()
        window.mainloop()
        return result
