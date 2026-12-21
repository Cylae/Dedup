"""Deterministic terminal clocks, cooperative interruption and journal boundaries."""

import hashlib
import io
import os
import sys
import threading
import time
import unittest
from contextlib import nullcontext, redirect_stderr, redirect_stdout
from unittest.mock import patch

from dedup import drive, journal, progress, reports, terminal
from dedup.__main__ import main, parser
from dedup.model import Entry
from dedup.progress import Progress, Stopped
from dedup.scan import Scanner
from dedup.storage import Policy
from tests.support import ROOT, Sandbox


class ActiveTime(unittest.TestCase):
    def setUp(self):
        self.now = 0.0
        self.stream = io.StringIO()
        self.meter = Progress(self.stream, True, 0.1, "drive", lambda: self.now)

    def line(self):
        return self.stream.getvalue().splitlines()[-1]

    def test_pause_resume_excludes_wait_and_switches_view_without_reset(self):
        meter = self.meter
        meter.start("Checking", {"C:": 80, "D:": 20})
        self.now = 2
        meter.advance("C:", 20)
        self.assertIn("ETA 00:06", self.line())
        meter.command("P")
        self.assertIn("PAUSED", self.line())
        self.now = 82
        meter.command(" ")
        self.assertIn("ETA 00:06", self.line())
        meter.command("v")
        self.assertIn("ETA 00:08", self.line())
        self.assertNotIn("C:", self.line())
        self.now += 2
        meter.advance("C:", 20)
        self.assertIn("ETA 00:06", self.line())
        self.now += 10
        meter._refresh()
        self.assertIn("ETA --:--", self.line())
        meter.command("?")
        self.assertIn("Q stop", self.stream.getvalue())

    def test_recent_window_responds_to_speed_change_and_staggered_volumes(self):
        self.meter.start("Hashing", {"C:": 360, "D:": 100}, "bytes")
        for i in range(1, 25):
            self.now = i
            self.meter.advance("C:", 5 if i <= 12 else 10)
        self.assertIn("ETA 00:18", self.line())
        self.now += 30
        self.meter.advance("D:", 10)
        self.assertIn("ETA --:--", self.line())
        self.now += 2
        self.meter.advance("D:", 20)
        self.assertIn("ETA 00:07", self.line())
        self.meter.start("Indexing")
        self.now += 2
        self.meter.advance("D:", 20)
        self.assertIn("ETA --:--", self.line())

    def test_shared_stop_wakes_paused_workers(self):
        self.meter.start("Indexing")
        other = self.meter.concurrent()
        other.start("Google Drive")
        self.meter.command("p")
        entered, stopped = threading.Event(), threading.Event()

        def wait():
            entered.set()
            try:
                other.checkpoint()
            except Stopped:
                stopped.set()

        worker = threading.Thread(target=wait, daemon=True)
        worker.start()
        self.assertTrue(entered.wait(2))
        self.assertFalse(stopped.wait(0.05))
        self.meter.command("Q")
        worker.join(2)
        self.assertTrue(stopped.is_set())
        self.assertFalse(worker.is_alive())
        with self.assertRaises(Stopped):
            self.meter.checkpoint()

    def test_real_listener_loop_shuts_down_and_resumes_after_input_loss(self):
        keys = iter(["h", "v", "p"])

        def read():
            if key := next(keys, None):
                return key
            raise OSError("console detached")

        with (
            patch.object(terminal, "keyboard", return_value=nullcontext(read)),
            Progress(self.stream, True, 0.1, "drive", keys=True) as meter,
        ):
            meter.start("Indexing")
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if "PAUSED" in self.stream.getvalue() and meter.gate.is_set():
                    break
                time.sleep(0.01)
            self.assertEqual(meter.scope, "total")
            self.assertIn("PAUSED", self.stream.getvalue())
            self.assertTrue(meter.gate.is_set())
        self.assertFalse(any(t.name == "Dedup keys" for t in threading.enumerate()))

    def test_interactive_only_and_no_keys_override(self):
        for flags in (
            ["--json", "--progress", "always"],
            ["--no-keys"],
            ["--progress", "plain"],
            ["--progress", "never"],
        ):
            args = parser().parse_args(["scan", ".", *flags])
            with (
                self.subTest(flags=flags),
                redirect_stderr(self.stream),
                patch.object(self.stream, "isatty", return_value=True),
                patch.object(terminal, "keyboard", side_effect=AssertionError),
            ):
                with progress.display(args):
                    pass
        with patch.object(sys, "stdin", io.StringIO("q")):
            with terminal.keyboard() as reader:
                self.assertIsNone(reader)
            self.assertEqual(sys.stdin.read(), "q")

    def test_narrow_output_and_resize(self):
        with patch.dict(os.environ, NO_COLOR="1"):
            for width in (20, 32, 54, 80, 120, 35):
                with patch("shutil.get_terminal_size", return_value=os.terminal_size((width, 25))):
                    self.meter.start("Hashing", {"C:": 100000}, "bytes")
                    self.now += 1
                    self.meter.advance("C:", 5000)
                    line = self.line()
                    self.assertLess(len(line), width)
                    self.assertIn("ETA 00:19", line)
                    self.assertIn("5%", line)
                    self.assertNotIn("\033", line)
        out = io.StringIO()
        with (
            redirect_stdout(out),
            patch.object(out, "isatty", return_value=True),
            patch.object(terminal, "width", return_value=34),
            patch.dict(os.environ, NO_COLOR="1"),
        ):
            reports.show(
                {
                    "command": "compare",
                    "comparison": [
                        dict(strategy="hardlink", hardlink=1, quarantine=0, trash=0, bytes=123)
                    ],
                }
            )
        self.assertIn("Logical 123 B", out.getvalue())
        self.assertLessEqual(max(map(len, out.getvalue().splitlines())), 34)


class SafeStop(Sandbox):
    def test_stop_after_first_committed_action_reports_recoverable_journal(self):
        keep = self.write("keep")
        self.write("first")
        self.write("second")
        preview = self.preview("--protect", keep)
        meter = Progress(io.StringIO(), False, 0.1, "total")
        original = journal.Journal._write

        def stop_after_intent(handle, row):
            original(handle, row)
            if row["phase"] == "intent":
                meter.command("q")

        err = io.StringIO()
        with (
            patch.object(progress, "display", return_value=meter),
            patch.object(journal.Journal, "_write", stop_after_intent),
            redirect_stderr(err),
        ):
            code = main(
                ["apply", preview["file"], "--state", str(self.state), "--execute", preview["approval"]]
            )
        self.assertEqual(code, 130)
        (path,) = (self.state / "sessions").glob("*.jsonl")
        self.assertIn(str(path), err.getvalue())
        self.assertEqual([r["phase"] for r in journal.read(path)], ["done"])
        self.assertEqual(sum(p.is_file() for p in self.files.iterdir()), 2)
        self.cli("restore", path, "--execute", "RESTORE")
        self.assertEqual(sum(p.is_file() for p in self.files.iterdir()), 3)

    def test_drive_only_size_match_is_counted_by_bytes_and_can_stop_mid_file(self):
        body = b"d" * (3 * 1024**2)
        self.write("a", body)
        remote = Entry(
            "archive:a", len(body), 0, "remote", source="drive", sha256=hashlib.sha256(body).hexdigest()
        )
        client = drive.Drive()
        stream = io.StringIO()
        with patch.object(client, "inventory", return_value=[remote]):
            with Progress(stream, False, 1, "total") as meter:
                result = Scanner(self.state, Policy(), progress=meter).run(
                    [self.files], client=client, remote="archive:"
                )
            self.assertEqual(result.groups[0].kind, "mixed")
            self.assertIn("3.0 MiB/3.0 MiB", stream.getvalue())
            meter = Progress(stream, False, 1, "total")
            advance = meter.advance

            def stop(key="", amount=1):
                advance(key, amount)
                if meter.label == "Hashing":
                    meter.command("q")

            with patch.object(meter, "advance", side_effect=stop), self.assertRaises(Stopped), meter:
                Scanner(self.state, Policy(), cache=True, progress=meter).run(
                    [self.files], client=client, remote="archive:"
                )
            self.assertFalse(self.state.exists())
            self.assertIn("Hashing stopped", stream.getvalue())

    def test_recursive_drive_deadline_excludes_paused_time(self):
        meter = Progress(io.StringIO(), False, 0.1, "total")
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="delayed"),
            meter,
        ):
            meter.start("Google Drive", unit="records")
            meter.command("p")
            resume = threading.Timer(1.6, meter.command, args=("p",))
            resume.start()
            try:
                client = drive.Drive(timeout=1, progress=meter)
                self.assertEqual(len(client.inventory("archive:")), 1)
            finally:
                resume.cancel()
                resume.join()

    def test_stop_unblocks_idle_drive_pipe_and_cleans_up(self):
        meter = Progress(io.StringIO(), False, 0.1, "total")
        client = drive.Drive(timeout=10)
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"

        def stop_when_listing():
            end = time.monotonic() + 4
            while time.monotonic() < end:
                process = client._listing
                if process is not None and "lsjson" in process.args:
                    break
                time.sleep(0.01)
            meter.command("q")

        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="timeout"),
        ):
            worker = threading.Thread(target=stop_when_listing, daemon=True)
            worker.start()
            with self.assertRaises(Stopped), meter:
                Scanner(self.state, Policy(), progress=meter).run(
                    [self.files], client=client, remote="archive:"
                )
            worker.join(5)
        self.assertFalse(worker.is_alive())
        self.assertIsNone(client._listing)
        self.assertFalse(client._cancelled.is_set())
        self.assertFalse(self.state.exists())
