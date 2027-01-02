"""Terminal progress, editable scan options and output isolation."""

import io
import json
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from dedup import drive
from dedup.__main__ import main, parser
from dedup.options import byte_count
from dedup.progress import Progress, disk, duration, size
from tests.support import ROOT, Sandbox


class Meter(unittest.TestCase):
    def test_phase_completed_in_one_clock_tick_has_no_remaining_time(self):
        stream = io.StringIO()
        with Progress(stream, False, 1, "total", lambda: 0) as meter:
            meter.start("Hashing", {"": 4096}, "bytes")
            meter.advance(amount=4096)
        self.assertIn("ETA 00:00", stream.getvalue().splitlines()[-1])

    def test_rate_eta_and_drive_totals(self):
        stream = io.StringIO()
        now = [0]
        with Progress(stream, False, 1, "drive", lambda: now[0]) as meter:
            meter.start("Checking", {"C:": 100, "D:": 8})
            now[0] = 0.2
            meter.advance("C:", 5)
            self.assertEqual(len(stream.getvalue().splitlines()), 1)
            now[0] = 5
            meter.advance("C:", 20)
            self.assertIn("25%  25/100 files  ETA 00:15  5.0/s", stream.getvalue())
            meter.advance("D:", 8)
            meter.advance("C:", 75)
        lines = stream.getvalue().splitlines()
        self.assertIn("Checking C:", lines[-2])
        self.assertIn("Checking D:", lines[-1])
        self.assertEqual(stream.getvalue().count("100%"), 2)
        self.assertNotIn("\r", stream.getvalue())
        self.assertEqual(duration(3601), "01:00:01")
        self.assertEqual(size(1024), "1.0 KiB")

    def test_combined_live_progress_fits_narrow_terminal(self):
        stream = io.StringIO()
        with patch("shutil.get_terminal_size", return_value=os.terminal_size((38, 12))):
            with Progress(stream, True, 1, "total") as meter:
                meter.start("Checking", {"C:": 100, "D:": 8})
                meter.advance("C:", 100)
                meter.advance("D:", 8)
        text = stream.getvalue()
        self.assertIn("\r", text)
        self.assertIn("100%", text)
        self.assertNotIn("C:", text)
        self.assertTrue(text.endswith("\n"))
        self.assertLess(max(map(len, text.splitlines())), 38)

    def test_interrupt_preserves_partial_count(self):
        stream = io.StringIO()
        with self.assertRaises(KeyboardInterrupt), Progress(stream, False, 1, "total") as meter:
            for item in meter.track("Applying", [1, 2]):
                if item == 2:
                    raise KeyboardInterrupt()
        self.assertIn("stopped", stream.getvalue())
        self.assertIn("50%", stream.getvalue())
        self.assertNotIn("100%", stream.getvalue())

    def test_closed_progress_stream_does_not_abort_work(self):
        stream = io.StringIO()
        stream.close()
        with Progress(stream, False, 1, "total") as meter:
            self.assertEqual(list(meter.track("Saving", [1, 2])), [1, 2])

    def test_units_and_invalid_controls(self):
        self.assertEqual(byte_count("2 GB"), 2000000000)
        self.assertEqual(byte_count("2GiB"), 2**31)
        self.assertEqual(byte_count("0"), 0)
        cli = parser()
        for option, value in (
            ("--progress-interval", "nan"),
            ("--progress-interval", "0"),
            ("--progress", "sometimes"),
            ("--limit", "-1"),
            ("--min-size", "1.5MB"),
            ("--min-size", "5iB"),
            ("--jobs", "5"),
            ("--timeout", "0"),
            ("--timeout", "86401"),
        ):
            with (
                self.subTest(option=option, value=value),
                redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                cli.parse_args(["scan", ".", option, value])


class Terminal(Sandbox):
    def test_invalid_audit_outputs_cannot_leave_partial_reports(self):
        first = self.root / "first.json"
        existing = self.write("occupied.txt")
        for second in (first, self.root / "invalid.csv", existing):
            with self.subTest(second=second), patch("dedup.audit.audit") as probe:
                self.cli("audit", self.files, "--report", first, "--report", second, error=True)
                probe.assert_not_called()
                self.assertFalse(first.exists())
                self.assertEqual(existing.read_bytes(), b"duplicate")

    def test_menu_prompts_for_scope_and_recovers_from_invalid_exclusions(self):
        self.write("matched.txt")
        self.write("other.txt")
        self.write("third.tmp")
        answers = [str(self.files), "8", "bad.ext", "8", "tmp", "7", str(self.state), ""]
        with patch("builtins.input", side_effect=answers):
            out, err = self.invoke("scan", "--customize", "--min-size", "0", "--json")
        self.assertIn("Expected a single extension", err)
        self.assertIn("State and excluded directories", err)
        self.assertEqual(json.loads(out)["stats"]["indexed"], 2)
        self.assertFalse(self.state.exists())

    def test_menu_without_scope_cancels_on_blank(self):
        with patch("builtins.input", return_value=""):
            out, _ = self.invoke("scan", "--customize")
        self.assertIn("Cancelled", out)
        self.assertFalse(self.state.exists())

    def invoke(self, *args, tty=False):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err), patch.object(err, "isatty", return_value=tty):
            result = main([*map(str, args), "--state", str(self.state)])
        self.assertEqual(result, 0, err.getvalue())
        return out.getvalue(), err.getvalue()

    def test_progress_uses_stderr_and_does_not_change_results(self):
        for i in range(8):
            self.write(str(i), bytes(200000) + bytes([i % 3]) + bytes(65536))
        self.write("small")
        self.write("small2")
        args = ("scan", self.files, "--min-size", 0, "--json", "--jobs", 4)
        expected, err = self.invoke(*args, tty=True)
        self.assertEqual(err, "")
        actual, log = self.invoke(*args, "--progress", "plain")
        self.assertEqual(actual, expected)
        key = disk(str(self.files))
        self.assertIn("Indexing " + key, log)
        self.assertIn("Checking " + key, log)
        self.assertIn("Hashing " + key, log)
        self.assertIn("10/10 files", log)
        self.assertEqual(log.count("100%"), 2)
        self.assertIn("ETA", log)
        self.assertNotIn("\r", log)
        self.assertEqual(json.loads(actual)["stats"]["groups"], 4)

    def test_summary_does_not_truncate_reports_or_approval(self):
        for name, data in (("a", b"first"), ("b", b"first"), ("c", b"second"), ("d", b"second")):
            self.write(name, data)
        report = self.root / "report.json"
        plan = self.root / "review.json"
        out, err = self.invoke(
            "plan", self.files, "--min-size", "0", "--summary", "--report", report, "--save", plan
        )
        self.assertEqual(err, "")
        self.assertIn("2 actions hidden", out)
        self.assertIn("Approval", out)
        self.assertEqual(len(json.loads(report.read_bytes())["groups"]), 2)
        self.assertEqual(len(json.loads(plan.read_bytes())["actions"]), 2)
        out, err = self.invoke("scan", self.files, "--min-size", 0, "--limit", 1, tty=True)
        self.assertEqual(out.count("  keep  "), 1)
        self.assertIn("\r", err)
        self.assertIn("100%", err)

    def test_cancel_menu_and_edit_one_click_without_persistence(self):
        self.write("a", bytes(1024))
        self.write("b", bytes(1024))
        self.write("tiny")
        with patch("builtins.input", return_value="q"):
            out, _ = self.invoke("one-click", self.files, "--customize")
        self.assertIn("Cancelled", out)
        self.assertFalse(self.state.exists())
        answers = [
            "invalid",
            "3",
            "0",
            "1",
            "1KiB",
            "3",
            "1",
            "2",
            "oldest",
            "9",
            "plain",
            "13",
            "yes",
            "14",
            "hardlink",
            "15",
            "yes",
            "",
            "",
        ]
        with patch("builtins.input", side_effect=answers), patch("webbrowser.open") as browser:
            out, err = self.invoke("one-click", self.files, "--customize", "--json")
        browser.assert_not_called()
        self.assertIn("Choose a listed number", err)
        self.assertIn("Comparing", err)
        self.assertIn("Saving", err)
        data = json.loads(out)
        self.assertEqual(data["stats"]["indexed"], 2)
        self.assertEqual(data["plan"]["policy"]["keep"], "oldest")
        self.assertEqual(data["plan"]["strategy"], "hardlink")
        self.assertEqual(data["plan"]["choices"], {})
        self.assertEqual(data["plan"]["actions"], [])
        self.assertFalse((self.state / "settings.json").exists())

    def test_selected_families_visible_in_plan_and_apply_previews(self):
        for name in ("a.mkv", "b.txt", "c.jpg"):
            self.write(name)
        path = self.root / "selection.json"
        created, _ = self.invoke(
            "plan", self.files, "--type", "text,video", "--min-size", 0, "--summary", "--save", path
        )
        rebuilt, _ = self.invoke("apply", path, "--summary")
        for preview in (created, rebuilt):
            self.assertEqual(preview.count("File types  video,text"), 1)
            self.assertIn("Preview only  1 action", preview)

    def test_cache_hits_peers_and_forced_silence(self):
        first = self.write("a", bytes(150000))
        (self.files / "alias").hardlink_to(first)
        self.write("b", bytes(150000))
        args = ("scan", self.files, "--min-size", 0, "--cache", "--json")
        _, quiet = self.invoke(*args, "--progress", "never", tty=True)
        self.assertEqual(quiet, "")
        out, log = self.invoke(*args, "--progress", "always", "--progress-scope", "total")
        self.assertIn("3/3 files", log)
        self.assertIn("293.0 KiB/293.0 KiB", log)
        self.assertEqual(json.loads(out)["stats"]["hits"], 2)

    def test_apply_and_recovery_with_progress(self):
        self.write("first")
        self.write("other")
        data = self.preview()
        result, log = self.invoke(
            "apply", data["file"], "--execute", data["approval"], "--json", "--progress", "plain"
        )
        self.assertIn("Applying", log)
        journal = json.loads(result)["journal"]
        result, log = self.invoke("restore", journal, "--execute", "RESTORE", "--progress", "plain")
        self.assertIn("Restoring", log)
        self.assertIn("restored", result)
        self.assertIn("Journal", result)
        self.assertIn(journal, self.invoke("sessions")[0])

    def test_restore_flags_an_uncertain_original_operation_even_when_ready(self):
        self.write("first")
        self.write("second")
        journal = Path(self.commit_plan(self.preview())["journal"])
        completed, _ = self.invoke("restore", journal)
        self.assertNotIn("uncertain", completed)
        intent, _ = journal.read_bytes().splitlines(keepends=True)
        journal.write_bytes(intent)
        preview, _ = self.invoke("restore", journal)
        self.assertIn("ready", preview)
        self.assertIn("Original operation uncertain", preview)

    def test_migration_and_configuration_text(self):
        self.write("one")
        out, log = self.invoke(
            "migrate", self.files, self.root / "new", "--execute", "MIGRATE", "--progress", "plain"
        )
        self.assertIn("Migration complete", out)
        for label in ("Inspecting", "Copying", "Verifying", "Staging"):
            self.assertIn(label, log)
        self.assertIn("Settings preview", self.invoke("configure")[0])

    def test_remote_and_local_inventory_have_separate_counts(self):
        self.write("test", b"test")
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="match"),
        ):
            out, err = self.invoke(
                "scan",
                self.files,
                "--drive",
                "archive:Photos",
                "--min-size",
                0,
                "--progress",
                "plain",
                "--json",
            )
        self.assertEqual(json.loads(out)["stats"]["groups"], 1)
        self.assertIn("Google Drive", err)
        self.assertIn("1/1 files", err)

    def test_drive_menu_validates_and_passes_listing_controls(self):
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="match"),
            patch.object(drive, "Drive", wraps=drive.Drive) as client,
            patch("builtins.input", side_effect=["15", "17", "15", "4", "16", "0", "16", "6", ""]),
        ):
            out, err = self.invoke(
                "scan", "--drive", "archive:Photos", "--min-size", 0, "--customize", "--json"
            )
        self.assertEqual(json.loads(out)["stats"]["drive"], 1)
        self.assertIn("Choose from 1 to 16", err)
        self.assertIn("Choose from 1 to 20", err)
        self.assertEqual(client.call_args.kwargs["checkers"], 4)
        self.assertEqual(client.call_args.kwargs["tps"], 6)
