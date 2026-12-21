"""Rate-limited stderr progress. No terminal dependency or control sequences in logs."""

import logging
import math
import os
import sys
import threading
import time
from collections import Counter, deque
from contextlib import ExitStack, contextmanager, nullcontext

from . import terminal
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
    live = tty and mode != "plain"
    return Progress(
        sys.stderr,
        live,
        args.progress_interval,
        args.progress_scope,
        keys=live and not args.json and not args.no_keys,
    )


class Stopped(KeyboardInterrupt):
    """Cooperative stop at a safe checkpoint."""


class Rate:
    """Bounded samples in active seconds. A long idle period invalidates the estimate."""

    def __init__(self, start, count=0):
        self.samples = deque([(start, count)], maxlen=52)
        self.last = start

    def add(self, now, count):
        self.last = now
        if now - self.samples[-1][0] >= 0.25:
            self.samples.append((now, count))
            while len(self.samples) > 2 and self.samples[1][0] <= now - 12:
                self.samples.popleft()

    def estimate(self, now, count):
        start, previous = self.samples[0]
        if now <= start or now - self.last >= 8:
            return 0
        return (count - previous) / (now - start)


class Progress:
    def __init__(self, stream, live, interval, scope, clock=time.perf_counter, *, keys=False):
        self.stream = stream
        self.live = live
        self.interval = interval
        self.scope = scope
        self.clock = clock
        self.keys = keys
        self.label = None
        self.width = 0
        self.console = self
        self.lock = threading.RLock()
        self.gate = threading.Event()
        self.gate.set()
        self.paused_at = None
        self.paused_time = 0.0
        self.stopping = False
        self.cancel = None
        self.other = None
        self.stack = ExitStack()

    def __enter__(self):
        if self.keys:
            with ExitStack() as stack:
                reader = stack.enter_context(terminal.keyboard())
                if reader:
                    self._help()
                    end = threading.Event()
                    thread = threading.Thread(
                        target=self._monitor, args=(reader, end), name="Dedup keys", daemon=True
                    )
                    thread.start()
                    stack.callback(thread.join)
                    stack.callback(end.set)
                self.stack = stack.pop_all()
        return self

    def concurrent(self):
        """Share commands, active time and output with a separate Drive phase."""
        meter = Progress(self.stream, self.live, self.interval, "total", self.clock)
        meter.console = self
        meter.lock = self.lock
        self.other = meter
        return meter

    def __exit__(self, exc_type, *_):
        self.stack.close()
        self.finish(stopped=exc_type is not None)

    def _now(self):
        root = self.console
        now = self.clock() if root.paused_at is None else root.paused_at
        return now - root.paused_time

    def active_time(self):
        """Read the same pause-adjusted clock from a background timeout monitor."""
        with self.lock:
            return self._now()

    def checkpoint(self):
        root = self.console
        if not root.gate.is_set():
            root.gate.wait()
        if root.stopping:
            raise Stopped("Stopped by user.")

    def abort_workers(self):
        """A failing producer must not wait forever for a paused peer on shutdown."""
        root = self.console
        with root.lock:
            if root.paused_at is not None:
                root.stopping = True
                root.gate.set()

    @contextmanager
    def interruptible(self, cancel):
        """Only a read-only Drive inventory may be interrupted inside a subprocess."""
        root = self.console
        with root.lock:
            root.cancel = cancel
        try:
            self.checkpoint()
            yield
        except (ValueError, OSError) as exc:
            if root.stopping:
                raise Stopped("Stopped by user.") from exc
            raise
        finally:
            with root.lock:
                root.cancel = None

    def _help(self):
        line = "P/Space pause   Q stop   V drive/total   H help"
        if terminal.width() < len(line):
            line = "P pause  Q stop  V view  H help"
        self._write(line, True, "1;36")

    def command(self, key):
        """Never throw asynchronously into a file operation or journal write."""
        with self.lock:
            if self.stopping:
                return
            key = key.lower()
            if key == "q":
                self.stopping = True
                self.gate.set()
                self._write("Stopping at the next safe checkpoint...", False, "1;33")
                if self.cancel:
                    self.cancel()
                return
            if key in ("p", " "):
                if self.paused_at is None:
                    self.paused_at = self.clock()
                    self.gate.clear()
                else:
                    self.paused_time += self.clock() - self.paused_at
                    self.paused_at = None
                    self.gate.set()
            elif key == "v":
                self.scope = "total" if self.scope == "drive" else "drive"
                self._write(f"View  {self.scope}", True, "36")
            elif key in ("h", "?"):
                self._help()
            else:
                return
            self._refresh(force=True)

    def _monitor(self, reader, end):
        while not end.wait(0.06):
            try:
                key = reader()
                if key:
                    self.command(key)
                if self.stopping:
                    break
                self._refresh()
            except (OSError, ValueError):
                # If the console disconnects, don't strand a paused worker.
                with self.lock:
                    if self.paused_at is not None and not self.stopping:
                        self.command("p")
                break

    def _refresh(self, force=False):
        with self.lock:
            if self.paused_at is not None:
                if force or not self.width:
                    self._write("PAUSED  |  P/Space resume   Q stop", False, "1;33")
                return
            active = self if self.label else self.other
            if active and active.label:
                now = self._now()
                if force or now >= active.next_update:
                    active.next_update = now + self.interval
                    active._draw(active.key, now, False)

    def start(self, label, totals=None, unit="files"):
        self.checkpoint()
        with self.lock:
            self.finish()
            self.label = label
            self.totals = totals or {}
            self.unit = unit
            self.done: Counter[str] = Counter()
            self.key = ""
            self.started = self._now()
            self.rates = {"": Rate(self.started)}
            self.next_update = self.started + self.interval
            self._draw("", self.started, False)

    def advance(self, key="", amount=1):
        with self.lock:
            self.key = key
            self.done[key] += amount
            now = self._now()
            if key:
                if key not in self.rates:
                    # Later volumes should not inherit the time spent waiting for earlier ones.
                    self.rates[key] = (
                        Rate(self.started) if len(self.rates) == 1 else Rate(now, self.done[key])
                    )
                self.rates[key].add(now, self.done[key])
            self.rates[""].add(now, sum(self.done.values()))
            if now >= self.next_update:
                self.next_update = now + self.interval
                self._draw(key, now, False)

    def finish(self, stopped=False):
        with self.lock:
            if self.label is None:
                return
            now = self._now()
            keys = sorted(self.done.keys() | self.totals.keys())
            if self.scope == "total" or not keys or "" in keys:
                keys = [""]
            for key in keys:
                self._draw(key, now, True, stopped)
            self.label = None

    def track(self, label, items, unit="items"):
        self.start(label, {"": len(items)}, unit)
        for item in items:
            self.checkpoint()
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
        rate = self.rates[key].estimate(now, count) if key in self.rates else 0
        label = self.label + (f" {key}" if key else "")
        if stopped:
            label += " stopped"
        if self.unit == "bytes":
            quantity = size(count) + (f"/{size(total)}" if total else "")
            speed = size(int(rate)) + "/s"
        else:
            quantity = f"{count:,}" + (f"/{total:,}" if total else "") + f" {self.unit}"
            speed = f"{rate:,.1f}/s"
        eta = "--:--"
        percent = None
        if total:
            percent = min(100, count * 100 // total)
            filled = percent // 5
            bar = f"[{'#' * filled}{'-' * (20 - filled)}] {percent:3}%"
            if count >= total:
                eta = "00:00"
            elif rate:
                eta = duration(max(1, math.ceil((total - count) / rate)))
        else:
            bar = "[done]" if final and not stopped else "[...]"
        timing = f"ETA {eta}" if not stopped and (total or not final) else ""
        line = f"{label}  {bar}  {quantity}  {timing}  {speed}  elapsed {duration(elapsed)}"
        log.debug("progress %s", line)
        root = self.console
        if self.live:
            if not final and (root.paused_at is not None or root.stopping):
                return
            if not final and self is not root and root.label:
                # The primary line includes the concurrent Drive count.
                return
            if not final and self.other and self.other.label:
                quantity += f"  |  Drive {sum(self.other.done.values()):,}"
            line = _compact(
                label, quantity, percent, timing, speed, elapsed, final and not stopped, terminal.width()
            )
        root._write(line, final, "1;33" if stopped else "32" if final else "36")

    def _write(self, line, final, color):
        if self.stream is None:
            return
        try:
            if self.live:
                width = terminal.width()
                line = line[:width]
                text = "\r" + terminal.paint(line.ljust(min(width, self.width)), color, self.stream)
                self.width = 0 if final else len(line)
                if final:
                    text += "\n"
            else:
                text = line + "\n"
            self.stream.write(text)
            self.stream.flush()
        except (OSError, ValueError):
            self.stream = None


def _compact(label, quantity, percent, timing, speed, elapsed, final, width):
    """Choose whole fields before sizing the bar. Keep the ETA visible on narrow screens."""
    marker = f"{percent}%" if percent is not None else "done" if final else "..."
    tail = "  ".join(s for s in (marker, timing) if s)
    label = label[: max(1, width - len(tail) - 2)]
    fallback = None
    for extra in ((quantity, speed, "elapsed " + duration(elapsed)), (quantity, speed), (quantity,), ()):
        if not extra and fallback:
            break
        right = "  ".join((tail, *extra))
        room = width - len(label) - len(right) - 6
        if room >= -4 and fallback is None:
            fallback = f"{label}  {right}"
        if room >= 6 and percent is not None:
            length = min(room, 24)
            fill = percent * length // 100
            return f"{label}  [{'=' * fill}{'.' * (length - fill)}]  {right}"
    return fallback or f"{label} {tail}"[:width]
