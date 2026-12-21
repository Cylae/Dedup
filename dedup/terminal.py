"""Interactive terminal helpers. Leave redirected streams and line prompts alone."""

import os
import shutil
import sys
import textwrap
from contextlib import contextmanager


def width():
    return max(1, shutil.get_terminal_size().columns - 1)


def paint(text, color, stream):
    if (
        not stream
        or not stream.isatty()
        or "NO_COLOR" in os.environ
        or os.environ.get("TERM") == "dumb"
        or (os.name == "nt" and not any(os.getenv(k) for k in ("WT_SESSION", "ANSICON", "TERM")))
    ):
        return text
    return f"\033[{color}m{text}\033[0m"


def heading(title, stream):
    line = f"Dedup  |  {title}"
    if not stream.isatty():
        return line
    columns = width()
    return paint(textwrap.fill(line, width=columns), "1;36", stream) + "\n" + "-" * min(columns, 78)


def fields(*cells):
    """Keep summary metrics together, moving whole fields to the next line as needed."""
    columns = width() if sys.stdout.isatty() else sys.maxsize
    line = ""
    for cell in cells:
        if line and len(line) + 3 + len(cell) > columns:
            print(line)
            line = ""
        line = line + "   " + cell if line else cell
    print(line)


@contextmanager
def keyboard():
    """Return a nonblocking single-key reader, scoped strictly to progress display."""
    if not sys.stdin or sys.stdin.closed or not sys.stdin.isatty():
        yield None
        return
    if sys.platform == "win32":
        import msvcrt

        def windows_key():
            if not msvcrt.kbhit():
                return ""
            key = msvcrt.getwch()
            if key in ("\0", "\xe0"):
                msvcrt.getwch()  # Ignore the scan code of an extended key.
                return ""
            return key

        yield windows_key
    else:
        import select
        import termios
        import tty

        try:
            fd = sys.stdin.fileno()
            previous = termios.tcgetattr(fd)
            tty.setcbreak(fd, termios.TCSANOW)
        except (OSError, ValueError, termios.error):
            yield None
            return

        def posix_key():
            return os.read(fd, 1).decode("ascii", "ignore") if select.select([fd], [], [], 0)[0] else ""

        try:
            yield posix_key
        finally:
            termios.tcsetattr(fd, termios.TCSANOW, previous)
