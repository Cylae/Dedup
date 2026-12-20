"""One-click with temporary local roots and an offline Google Drive subprocess."""

import json
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from dedup import drive, picker
from tests.support import ROOT, Sandbox


class CombinedReview(Sandbox):
    def setUp(self):
        super().setUp()
        self.second = self.root / "second disk"
        self.second.mkdir()
        self.roots = [str(self.files), str(self.second)]
        self.discover = self.enterContext(
            patch("dedup.filesystem.local_drives", return_value=(self.roots, ["unavailable volume"]))
        )
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        self.command = self.enterContext(
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture)))
        )
        self.enterContext(patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="match"))
        self.browser = self.enterContext(patch("webbrowser.open", return_value=True))

    def test_one_group_across_both_disks_and_drive_in_a_single_bundle(self):
        first = self.write("one.txt", b"test")
        second = self.second / "two.txt"
        second.write_bytes(b"test")

        def combined(roots, profiles, file_type):
            self.assertEqual(roots, self.roots)
            self.assertEqual(profiles(), ["archive:"])
            return "mixed", "archive:", file_type

        with patch.object(picker, "choose_scope", side_effect=combined):
            result = self.cli("one-click", "--choose")
        self.discover.assert_called_once()
        self.assertEqual(result["stats"]["indexed"], 3)
        self.assertEqual(result["stats"]["skipped"], 1)
        self.assertEqual(result["warnings"], ["unavailable volume"])
        (group,) = result["groups"]
        self.assertEqual(group["kind"], "mixed")
        self.assertEqual(
            {e["path"] for e in group["entries"]},
            {str(first), str(second), "archive:Photos/O'Brien & famille.jpg"},
        )
        html, csv = map(Path, result["reports"])
        self.browser.assert_called_once_with(html.as_uri())
        self.assertEqual(set(html.parent.iterdir()), {html, csv, Path(result["file"])})
        plan = json.loads(Path(result["file"]).read_bytes())
        self.assertEqual((plan["roots"], plan["drive"]), (self.roots, "archive:"))
        self.assertEqual([row["action"] for row in plan["actions"]], ["quarantine"])
        self.assertEqual(first.read_bytes(), second.read_bytes())
        self.assertFalse((self.state / "sessions").exists())
        self.assertEqual(self.cli("apply", result["file"])["approval"], result["approval"])
        self.discover.assert_called_once()

    def test_command_line_and_saved_drive_exclusion(self):
        self.write("only local.txt", b"test")
        (self.second / "excluded.txt").write_bytes(b"test")
        self.cli("configure", "--exclude", self.second, "--min-size", 0, "--execute", "SAVE")
        result = self.cli("one-click", "--all-drives", "--drive", "archive:", "--no-open")
        self.assertEqual(result["plan"]["roots"], [str(self.files)])
        self.assertEqual(result["stats"]["local"], 1)
        self.assertEqual(result["groups"][0]["kind"], "mixed")
        self.browser.assert_not_called()

    def test_menu_can_exclude_a_whole_drive_before_scanning(self):
        with patch("builtins.input", side_effect=["7", str(self.second), ""]):
            result = self.cli("one-click", "--all-drives", "--customize", "--no-open")
        self.assertEqual(result["plan"]["roots"], [str(self.files)])
        self.assertFalse((self.state / "settings.json").exists())

    def test_local_only_and_folder_modes_do_not_invoke_rclone(self):
        with patch.object(picker, "choose_scope", return_value=("local", None, "all")):
            local = self.cli("one-click", "--choose")
        self.assertEqual(local["plan"]["roots"], self.roots)
        self.assertIsNone(local["plan"]["drive"])
        with (
            patch.object(picker, "choose_scope", return_value=("folder", None, "all")),
            patch("dedup.__main__._choose_folder", return_value=str(self.files)),
        ):
            folder = self.cli("one-click", "--choose")
        self.assertEqual(folder["plan"]["roots"], [str(self.files)])
        self.assertFalse(folder["warnings"])
        self.command.assert_not_called()

    def test_cancellation_and_ambiguous_or_empty_scopes_never_fall_back(self):
        with patch.object(picker, "choose_scope", return_value=None):
            self.assertTrue(self.cli("one-click", "--choose")["cancelled"])
        self.cli("one-click", self.files, "--all-drives", error=True)
        self.cli("one-click", "--choose", "--drive", "archive:", error=True)
        self.discover.return_value = ([], [])
        self.cli("one-click", "--all-drives", "--drive", "archive:", error=True)
        self.command.assert_not_called()
        self.browser.assert_not_called()
        self.assertFalse(self.state.exists())

    def test_drive_failure_cannot_publish_a_local_only_review(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "error"
        message = self.cli("one-click", "--all-drives", "--drive", "archive:", error=True)
        self.assertIn("status 5", message)
        self.browser.assert_not_called()
        self.assertFalse(self.state.exists())


class ScopePicker(unittest.TestCase):
    def interact(self, profiles, click):
        try:
            import tkinter as tk
        except ImportError:
            self.skipTest("Tk is optional")
        try:
            window = tk.Tk()
        except tk.TclError:
            self.skipTest("Tk display unavailable")
        window.withdraw()
        errors = []

        def simulate():
            try:
                (panel,) = window.winfo_children()
                widgets = panel.winfo_children()
                buttons = {
                    w["text"]: w for w in widgets if w.winfo_class() in ("TButton", "TRadiobutton")
                }
                (combo,) = [w for w in widgets if w.winfo_class() == "TCombobox"]
                click(buttons, combo)
            except Exception as exc:
                errors.append(exc)
            finally:
                window.quit()

        window.after_idle(simulate)
        with patch.object(tk, "Tk", return_value=window), patch.object(window, "deiconify"):
            result = picker.choose_scope(["C:\\", "D:\\"], profiles)
        if errors:
            raise errors[0]
        return result

    def test_only_profile_is_ready_to_scan(self):
        def select(buttons, combo):
            buttons["All local drives + Google Drive"].invoke()
            self.assertEqual(combo.get(), "archive:")
            start = buttons["Choose folder…"]
            self.assertEqual(start["text"], "Start scan")
            start.invoke()

        self.assertEqual(self.interact(lambda: ["archive:"], select), ("mixed", "archive:", "all"))

    def test_multiple_file_families(self):
        def select(buttons, combo):
            menu_button = next(
                w for w in combo.master.winfo_children() if w.winfo_class() == "TMenubutton"
            )
            menu = menu_button.nametowidget(menu_button["menu"])
            menu.invoke("Videos")
            menu.invoke("Plain text and notes")
            buttons["Choose folder…"].invoke()

        self.assertEqual(self.interact(lambda: [], select), ("folder", None, "video,text"))

    def test_multiple_profiles_require_explicit_selection(self):
        profiles = Mock(return_value=["account one:", "account two:"])

        def select(buttons, combo):
            profiles.assert_not_called()
            buttons["All local drives + Google Drive"].invoke()
            start = buttons["Choose folder…"]
            self.assertTrue(start.instate(["disabled"]))
            combo.current(1)
            combo.event_generate("<<ComboboxSelected>>")
            start.invoke()

        self.assertEqual(self.interact(profiles, select), ("mixed", "account two:", "all"))

    def test_missing_profile_blocks_combined_scan_but_allows_local_choice(self):
        def select(buttons, combo):
            buttons["All local drives + Google Drive"].invoke()
            start = buttons["Choose folder…"]
            self.assertTrue(start.instate(["disabled"]))
            buttons["All local drives"].invoke()
            start.invoke()

        for profiles in (Mock(return_value=[]), Mock(side_effect=OSError("rclone missing"))):
            self.assertEqual(self.interact(profiles, select), ("local", None, "all"))
