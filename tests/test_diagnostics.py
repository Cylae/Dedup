"""Diagnostics are isolated from stdout, recovery and the files being reviewed."""

import io
import threading
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from dedup import diagnostics
from dedup.__main__ import _open_report, main
from tests.support import Sandbox


class Diagnostics(Sandbox):
    def logs(self):
        return list((self.state / "logs").glob("*.log"))

    def test_trace_includes_workers_and_decisions_without_changing_json(self):
        for name in ("α.txt", "β.txt"):
            self.write(name, b"private test content")
        args = ("scan", self.root, "--min-size", 0, "--jobs", 2)
        expected = self.cli(*args)
        self.assertFalse(self.state.exists())
        self.assertEqual(self.cli(*args, "--trace", "--progress", "never"), expected)
        (path,) = self.logs()
        text = path.read_text(encoding="utf-8")
        for token in (
            "TRACE",
            "α.txt",
            "read start",
            "read done",
            "ThreadPoolExecutor",
            "finished command",
        ):
            self.assertIn(token, text)
        self.assertNotIn("private test content", text)
        self.cli(*args, "--debug", "--no-log")
        self.assertEqual(self.logs(), [path])
        self.assertFalse((self.state / "sessions").exists())

    def test_report_paths_and_browser_failure_are_recorded_after_summary(self):
        self.write("a")
        self.write("b")
        out, err = io.StringIO(), io.StringIO()

        def fail(uri):
            self.assertIn("report.html", out.getvalue())
            raise OSError("launch failed")

        with redirect_stderr(err), redirect_stdout(out), patch("webbrowser.open", side_effect=fail):
            status = main(
                ["one-click", str(self.files), "--summary", "--debug", "--state", str(self.state)]
            )
        self.assertEqual(status, 0)
        (path,) = self.logs()
        self.assertIn(str(path), err.getvalue())
        self.assertIn("manually", err.getvalue())
        text = path.read_text(encoding="utf-8")
        for token in (
            "Checking",
            "comparison=",
            "plan.json",
            "actions.csv",
            "report.html",
            "launch failed",
        ):
            self.assertIn(token, text)
        self.assertNotIn("TRACE", text)

    def test_blocked_browser_times_out_and_monitor_reports_stack(self):
        stop = threading.Event()
        err = io.StringIO()
        try:
            with (
                patch.object(diagnostics, "HEARTBEAT", 0.01),
                redirect_stderr(err),
                diagnostics.session(self.state, "one-click", diagnostics.TRACE, False),
                patch("webbrowser.open", side_effect=lambda uri: stop.wait(3)),
            ):
                _open_report(self.root / "report.html", timeout=0.3)
        finally:
            stop.set()
        self.assertIn("No browser response", err.getvalue())
        (path,) = self.logs()
        text = path.read_text(encoding="utf-8")
        self.assertIn("heartbeat", text)
        self.assertIn("_open_report", text)
        self.assertFalse(any(t.name == "Diagnostics" for t in threading.enumerate()))

    def test_traceback_survives_failure_and_next_command_has_its_own_log(self):
        self.cli("scan", self.root / "missing", "--debug", error=True)
        (path,) = self.logs()
        text = path.read_text(encoding="utf-8")
        self.assertIn("Traceback", text)
        self.assertIn("failed command=scan", text)
        self.cli("sessions", "--debug")
        self.assertEqual(len(self.logs()), 2)
        self.assertEqual(path.read_text(encoding="utf-8"), text)

    def test_unavailable_log_directory_does_not_break_preview(self):
        self.state.mkdir()
        occupied = self.state / "logs"
        occupied.write_bytes(b"existing")
        self.write("a")
        data = self.cli("scan", self.files, "--min-size", 0, "--debug")
        self.assertEqual(data["stats"]["indexed"], 1)
        self.assertEqual(occupied.read_bytes(), b"existing")

    def test_failed_log_write_does_not_interrupt_a_journaled_operation(self):
        self.write("a")
        self.write("b")
        preview = self.preview()
        real_open = Path.open

        def broken_log(path, *args, **kwargs):
            if path.suffix == ".log":
                stream = io.StringIO()
                stream.close()
                return stream
            return real_open(path, *args, **kwargs)

        with patch.object(Path, "open", broken_log):
            data = self.cli("apply", preview["file"], "--execute", preview["approval"], "--debug")
        self.assertEqual(data["completed"], 1)
        self.assertTrue(Path(data["journal"]).is_file())
