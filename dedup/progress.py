"""Rate-limited stderr progress. No terminal dependency or control sequences in logs."""

import logging
import math
import os
import shutil
import sys
import threading
import time
from collections import Counter
from contextlib import nullcontext

from .diagnostics import log


def duration(seconds):
    minutes, seconds = divmod(int(seconds), 60)
    hours, minutes = divmod(minutes, 60)
    return f"{hours:02}:{minutes:02}:{seconds:02}" if hours else f"{minutes:02}:{seconds:02}"


def size(value):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB", "PiB"):
        if value < 1024 or unit == "PiB":
            break
        value /= 1024
    return f"{value:.1f} {unit}" if unit != "B" else f"{value:,} B"


def disk(path):
    return path[:2].upper() if os.name == "nt" else "/"


def display(args):
    mode = getattr(args, "progress", "never")
    tty = sys.stderr is not None and not sys.stderr.closed and sys.stderr.isatty()
    if (
        mode == "never"
        or sys.stderr is None
        or sys.stderr.closed
        or (mode == "auto" and (args.json or not tty))
    ):
        if hasattr(args, "progress") and log.isEnabledFor(logging.DEBUG):
            return Progress(None, False, 5, "drive")
        return nullcontext()
    return Progress(sys.stderr, tty and mode != "plain", args.progress_interval, args.progress_scope)


class Progress:
    def __init__(self, stream, live, interval, scope, clock=time.perf_counter):
        self.stream = stream
        self.live = live
        self.interval = interval
        self.scope = scope
        self.clock = clock
        self.lock = threading.Lock()
        self.label = None
        self.width = 0
        self._console = None
        self._write_lock = threading.Lock()

    def __enter__(self):
        return self

    def concurrent(self):
        """Keep a separate clock and counter for the concurrent Drive listing."""
        meter = Progress(self.stream, self.live, self.interval, "total", self.clock)
        meter._console = self
        return meter

    def __exit__(self, exc_type, *_):
        self.finish(stopped=exc_type is not None)

    def start(self, label, totals=None, unit="files"):
        self.finish()
        self.label = label
        self.totals = totals or {}
        self.unit = unit
        self.done: Counter[str] = Counter()
        self.started = self.clock()
        self.next_update = self.started + self.interval
        self._draw("", self.started, False)

    def advance(self, key="", amount=1):
        with self.lock:
            self.done[key] += amount
            now = self.clock()
            if now >= self.next_update:
                self.next_update = now + self.interval
                self._draw(key, now, False)

    def finish(self, stopped=False):
        if self.label is None:
            return
        now = self.clock()
        keys = sorted(self.done.keys() | self.totals.keys())
        if self.scope == "total" or not keys or "" in keys:
            keys = [""]
        for key in keys:
            self._draw(key, now, True, stopped)
        self.label = None

    def track(self, label, items, unit="items"):
        self.start(label, {"": len(items)}, unit)
        for item in items:
            yield item
            self.advance()
        self.finish()

    def _draw(self, key, now, final, stopped=False):
        if self.label is None:
            return
        if self.scope == "total" or "" in self.totals:
            key = ""
        count = self.done[key] if key else sum(self.done.values())
        total = self.totals.get(key) if key else sum(self.totals.values())
        elapsed = now - self.started
        rate = count / elapsed if elapsed > 0 else 0
        label = self.label + (f" {key}" if key else "")
        if stopped:
            label += " stopped"
        if self.unit == "bytes":
            quantity = size(count) + (f"/{size(total)}" if total else "")
            speed = size(int(rate)) + "/s"
        else:
            quantity = f"{count:,}" + (f"/{total:,}" if total else "") + f" {self.unit}"
            speed = f"{rate:,.1f}/s"
        if total:
            percent = min(100, count * 100 // total)
            filled = percent // 5
            bar = f"[{'#' * filled}{'-' * (20 - filled)}] {percent:3}%"
            if count >= total:
                eta = "00:00"
            else:
                eta = duration(math.ceil((total - count) / rate)) if rate else "--:--"
        else:
            bar = "[done]" if final and not stopped else "[...]"
            eta = "--:--"
        timing = f"ETA {eta}" if not stopped and (total or not final) else ""
        line = f"{label}  {bar}  {quantity}  {timing}  {speed}  elapsed {duration(elapsed)}"
        log.debug("progress %s", line)
        console = self._console or self
        with console._write_lock:
            console._write(line, label, bar, timing, quantity, speed, percent if total else None, final)

    def _write(self, line, label, bar, timing, quantity, speed, percent, final):
        if self.stream is None:
            return
        try:
            if self.live:
                width = max(1, shutil.get_terminal_size().columns - 1)
                if len(line) > width:
                    line = f"{label} {bar} {timing} {quantity} {speed}"
                if len(line) > width:
                    indicator = f"{percent}%" if percent is not None else ""
                    line = f"{label} {indicator} {timing} {quantity}"
                line = line[:width]
                text = "\r" + line.ljust(min(width, self.width))
                self.width = 0 if final else len(line)
                if final:
                    text += "\n"
            else:
                text = line + "\n"
            self.stream.write(text)
            self.stream.flush()
        except (OSError, ValueError):
            # Losing a log pipe must never interrupt a journaled operation.
            self.stream = None
