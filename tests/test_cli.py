"""End-to-end review, reporting, authorization and configuration tests."""

import csv
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from dedup import drive
from dedup.__main__ import parser
from dedup.reports import sheet
from dedup.scan import Scanner
from dedup.storage import parse
from tests.support import ROOT, Sandbox


class OneClick(Sandbox):
    def test_temporary_directory_disappears_after_hashing(self):
        temporary = self.write("tmp/apply_patch.bat")
        original = self.write("original")
        copy = self.write("copy")
        run = Scanner.run

        def remove_after_scan(scanner, *args, **kwargs):
            scan = run(scanner, *args, **kwargs)
            self.assertEqual(len(scan.groups[0].entries), 3)
            temporary.unlink()
            temporary.parent.rmdir()
            return scan

        with patch.object(Scanner, "run", remove_after_scan):
            data = self.cli("one-click", self.files, "--no-open", "--protect", original)
        self.assertEqual(data["stats"]["skipped"], 1)
        self.assertIn(str(temporary), data["warnings"][0])
        self.assertEqual(data["stats"]["potential"], copy.stat().st_size)
        self.assertEqual(len(data["comparison"]), 5)
        self.assertTrue(all(Path(report).is_file() for report in data["reports"]))
        (action,) = data["plan"]["actions"]
        self.assertEqual(action["target"]["path"], str(copy))
        self.assertEqual(self.cli("apply", data["file"])["approval"], data["approval"])

    def test_one_click_produces_preview_bundle_and_does_not_scan_it_again(self):
        original = self.write("original.txt")
        copy = self.write("copy ♥ 文件.txt")
        self.write("different.txt", b"differs!!")
        with patch("webbrowser.open", return_value=True) as browser:
            data = self.cli("One-click", self.root, "--protect", original)
        html, csv_path = map(Path, data["reports"])
        browser.assert_called_once_with(html.as_uri())
        self.assertIn("Duplicate explorer", html.read_text(encoding="utf-8"))
        self.assertIn("copy", csv_path.read_text(encoding="utf-8"))
        self.assertEqual(data["plan"]["actions"][0]["target"]["path"], str(copy))
        self.assertEqual(data["plan"], json.loads(Path(data["file"]).read_bytes()))
        self.assertEqual(len(data["comparison"]), 5)
        self.assertEqual(len(data["approval"]), 64)
        self.assertTrue(copy.exists() and original.exists())
        self.assertFalse((self.state / "sessions").exists())
        with patch("webbrowser.open") as browser:
            second = self.cli("one-click", self.root, "--protect", original, "--no-open")
            browser.assert_not_called()
        self.assertEqual(second["stats"], data["stats"])
        self.assertNotEqual(data["file"], second["file"])
        self.assertEqual(data["approval"], second["approval"])
        self.assertEqual(self.commit_plan(data)["completed"], 1)

    def test_honors_saved_minimum(self):
        self.write("one")
        self.write("two")
        self.cli("configure", "--min-size", 20, "--execute", "SAVE")
        self.assertEqual(self.cli("one-click", self.files, "--no-open")["stats"]["groups"], 0)

    def test_dialog_can_cancel_without_creating_state(self):
        with patch("dedup.__main__._choose_folder", return_value=""):
            self.assertTrue(self.cli("one-click", "--pick")["cancelled"])
        self.assertFalse(self.state.exists())

    def test_picker_does_not_expand_scope(self):
        with patch("dedup.__main__._choose_folder", return_value=str(self.files)):
            self.cli("one-click", self.files, "--pick", error=True)
            self.cli("one-click", "--pick", "--no-open")

    @unittest.skipUnless(os.name == "nt", "Windows launcher")
    def test_click_launcher_handles_spaces_without_a_browser(self):
        self.write("first")
        self.write("second")
        result = subprocess.run(
            [str(ROOT / "One-Click.cmd"), self.files, "--no-open", "--state", self.state, "--json"],
            cwd=ROOT,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=30,
            check=True,
        )
        self.assertEqual(json.loads(result.stdout)["stats"]["groups"], 1)
        (log,) = (self.state / "logs").glob("*.log")
        self.assertIn("level=DEBUG", log.read_text(encoding="utf-8"))

    def test_current_directory_default_in_portable_cli(self):
        from scripts.build import build

        bundle = build(self.root / "dedup.pyz")
        self.write("a")
        self.write("b")
        result = subprocess.run(
            [sys.executable, "-B", "-I", bundle, "one-click", "--json", "--no-open"],
            cwd=self.files,
            capture_output=True,
            check=True,
            timeout=30,
        )
        self.assertEqual(json.loads(result.stdout)["stats"]["groups"], 1)


class Interface(Sandbox):
    def test_no_scope_and_blank_drive_never_expand_a_scan(self):
        for args in [("scan",), ("scan", ""), ("scan", "--drive", ""), ("compare",), ("plan",)]:
            with self.subTest(args=args):
                self.cli(*args, error=True)
        self.assertFalse(self.state.exists())

    def test_missing_or_lookalike_approval_is_rejected(self):
        self.write("a")
        copy = self.write("b")
        data = self.preview()
        dry = self.cli("apply", data["file"])
        self.assertEqual(dry["approval"], data["approval"])
        for approval in ("", "EXECUTE", data["approval"][:-1], data["approval"].upper()):
            self.cli("apply", data["file"], "--execute", approval, error=True)
        self.assertFalse(self.state.exists())
        self.assertTrue(copy.exists())

    def test_tokens_are_exact_and_never_accepted_by_read_only_commands(self):
        import io
        from contextlib import redirect_stderr

        for args in (
            ["restore", "file", "--execute", "restore"],
            ["drivefs", "--execute", "PURGE "],
            ["compare", "--execute", "EXECUTE"],
            ["one-click", "--exec", "yes"],
        ):
            with self.subTest(args=args), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parser().parse_args(args)

    def test_config_merged_preview_and_explicit_clear(self):
        original = self.write("keep")
        self.write("match")
        self.write("skip.bak")
        self.write("also.tmp")
        args = ("configure", "--protect", original, "--exclude-ext", "BAK", "--min-size", 0)
        self.cli(*args)
        self.assertFalse(self.state.exists())
        self.cli(*args, "--execute", "SAVE")
        config = self.cli("configure", "--keep", "newest", "--execute", "SAVE")
        self.assertEqual(config["settings"]["protect"], [str(original)])
        result = self.cli("scan", self.files, "--exclude-ext", ".tmp")
        self.assertEqual(result["stats"]["indexed"], 2)
        self.assertEqual(result["groups"][0]["entries"][0]["path"], str(original))
        self.cli("configure", "--clear", "protect", "--execute", "SAVE")
        self.assertEqual(self.cli("configure")["settings"]["protect"], [])

    def test_bad_config_is_never_overwritten(self):
        self.state.mkdir()
        path = self.state / "settings.json"
        for invalid in [b"{}", b"{", b'{"a":1,"A":2}', b'{"live":true}', b"\xff"]:
            path.write_bytes(invalid)
            self.cli("configure", "--min-size", 0, "--execute", "SAVE", error=True)
            self.assertEqual(path.read_bytes(), invalid)

    def test_failed_options_do_not_start_a_scan(self):
        for option in (
            ("--min-size", -1),
            ("--min-size", 2**64),
            ("--exclude-ext", "a.b"),
            ("--exclude", self.state),
            ("--protect", ""),
            ("--report", self.state / "plan.json"),
        ):
            with self.subTest(option=option):
                self.cli("scan", self.files, *option, error=True)
        self.assertFalse(self.state.exists())

    def test_json_is_strict(self):
        for invalid in [b'{"count":NaN}', b'{"a":{"b":1,"B":2}}', b"\xff"]:
            with self.assertRaises(ValueError):
                parse(invalid)

    def test_interactive_selection_preserves_only_reviewed_targets(self):
        for name in "abc":
            self.write(name)
        with patch("builtins.input", side_effect=["1 1", "99", "2,3"]):
            review = self.preview("--review")
        self.assertEqual(len(review["plan"]["actions"]), 1)
        self.commit_plan(review)
        self.assertEqual(sum(p.is_file() for p in self.files.iterdir()), 2)

    def test_reports_are_new_files_and_csv_has_headers_for_zero_groups(self):
        path = self.root / "report.csv"
        self.cli("scan", self.files, "--report", path)
        content = path.read_bytes()
        self.assertEqual(len(content.splitlines()), 1)
        self.cli("scan", self.files, "--report", path, error=True)
        self.assertEqual(path.read_bytes(), content)
        for value in ("=now()", "+33", "-8", "@file", "\tuser", "   =x"):
            self.assertEqual(sheet(value), "'" + value)

    def test_scan_compare_and_action_reports_are_distinct(self):
        self.write("original")
        self.write("copy,2")
        for cmd, expected in (("compare", 5), ("scan", 2), ("plan", 1)):
            path = self.root / (cmd + ".csv")
            report = path.with_suffix(".json")
            self.cli(cmd, self.files, "--min-size", 0, "--report", path, "--report", report)
            with path.open(encoding="utf-8", newline="") as stream:
                self.assertEqual(len(list(csv.DictReader(stream))), expected)
            self.assertEqual(json.loads(report.read_bytes())["command"], cmd)
        self.assertFalse(self.state.exists())

    def test_drive_only_and_hybrid_through_real_subprocess_boundary(self):
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        self.write("local", b"test")
        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="match"),
        ):
            result = self.cli("scan", "--drive", "archive:Photos", "--min-size", 0)
            self.assertEqual(result["stats"]["drive"], 1)
            data = self.preview("--strategy", "trash", "--drive", "archive:Photos")
            self.assertEqual(data["groups"][0]["kind"], "mixed")
            self.assertEqual(data["plan"]["actions"][0]["action"], "trash")
            os.environ["DEDUP_DRIVE_FIXTURE"] = "drift"
            self.commit_plan(data, error=True)
            self.assertFalse((self.state / "sessions").exists())
            os.environ["DEDUP_DRIVE_FIXTURE"] = "match"
            result = self.commit_plan(data)
            self.assertEqual(result["completed"], 1)
            self.assertEqual(self.cli("restore", result["journal"])["items"], [])
