"""Private, per-command troubleshooting logs, separate from recovery journals."""

import logging
import os
import sys
import threading
import time
from contextlib import contextmanager, suppress
from datetime import UTC, datetime
from pathlib import Path
from uuid import uuid4

from . import __version__

TRACE = 5
HEARTBEAT = 15
log = logging.getLogger("dedup.diagnostics")
log.propagate = False
log.setLevel(logging.CRITICAL + 1)


def _notice(message):
    with suppress(OSError, ValueError):
        if sys.stderr is not None:
            print(message, file=sys.stderr, flush=True)


class _Handler(logging.StreamHandler):
    def handleError(self, record):
        self.setLevel(logging.CRITICAL + 1)
        _notice("Warning: diagnostic log write failed. Continuing without logging.")


def _heartbeat(stop, start):
    while not stop.wait(HEARTBEAT):
        frames = sys._current_frames()
        for thread in threading.enumerate():
            if thread is threading.current_thread() or thread.ident is None:
                continue
            frame = frames.get(thread.ident)
            stack = []
            while frame:
                code = frame.f_code
                stack.append(f"{Path(code.co_filename).name}:{frame.f_lineno} {code.co_name}")
                frame = frame.f_back
            log.debug(
                "heartbeat elapsed=%.1fs thread=%s stack=%s",
                time.monotonic() - start,
                thread.name,
                " <- ".join(stack[:12]),
            )
        frames.clear()


@contextmanager
def session(state, command, level, live):
    from .storage import mkdir

    if not level:
        yield
        return
    stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
    try:
        path = mkdir(state / "logs") / f"{stamp}-{command}-{uuid4().hex[:8]}.log"
        stream = path.open("x", encoding="utf-8", errors="backslashreplace")
    except (OSError, ValueError) as exc:
        _notice(f"Warning: cannot start diagnostic log ({exc}). Continuing without logging.")
        yield
        return

    _notice(f"Diagnostic log  {path}")
    handler = _Handler(stream)
    formatter = logging.Formatter(
        "%(asctime)s.%(msecs)03dZ %(levelname)s [%(threadName)s] %(message)s",
        datefmt="%Y-%m-%dT%H:%M:%S",
    )
    formatter.converter = time.gmtime
    handler.setFormatter(formatter)
    logging.addLevelName(TRACE, "TRACE")
    log.addHandler(handler)
    log.setLevel(level)
    start = time.monotonic()
    stop = threading.Event()
    monitor = threading.Thread(target=_heartbeat, args=(stop, start), name="Diagnostics", daemon=True)
    try:
        log.info(
            "start command=%s live=%s version=%s python=%s platform=%s pid=%s level=%s state=%r",
            command,
            live,
            __version__,
            sys.version.split()[0],
            sys.platform,
            os.getpid(),
            logging.getLevelName(level),
            str(state),
        )
        try:
            monitor.start()
        except RuntimeError:
            log.exception("Cannot start heartbeat, continuing with event logs only")
        yield
    except BaseException:
        log.exception("failed command=%s elapsed=%.3fs", command, time.monotonic() - start)
        raise
    else:
        log.info("finished command=%s elapsed=%.3fs", command, time.monotonic() - start)
    finally:
        stop.set()
        if monitor.is_alive():
            monitor.join()
        log.removeHandler(handler)
        log.setLevel(logging.CRITICAL + 1)
        handler.close()
        with suppress(OSError):
            stream.close()
