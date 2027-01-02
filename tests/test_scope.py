"""One-click with temporary local roots and an offline Google Drive subprocess."""

import gc
import hashlib
import io
import json
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import Mock, patch

from dedup import drive, picker, plan
from dedup.__main__ import main
from dedup.model import Entry, Group, Scan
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

        def combined(roots, profiles, file_type, keep, sha256_only):
            self.assertEqual(roots, self.roots)
            self.assertEqual(profiles(), ["archive:"])
            return "mixed", "archive:", file_type, keep, sha256_only

        with (
            patch.object(picker, "choose_scope", side_effect=combined),
            patch.object(picker, "choose_strategy", return_value=("quarantine", False)) as choose,
            patch.object(picker, "confirm_plan", side_effect=AssertionError("JSON stays read-only")),
        ):
            result = self.cli("one-click", "--choose")
        choose.assert_called_once()
        self.assertEqual(choose.call_args.args[1], result["comparison"])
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

    def test_drive_only_scan_leaves_local_cache_untouched(self):
        self.write("one", b"test")
        self.write("two", b"test")
        self.cli("scan", self.files, "--cache", "--min-size", "0")
        path = self.state / "hashes.json"
        before = path.read_bytes()
        self.cli("scan", "--drive", "archive:", "--cache", "--min-size", "0")
        self.assertEqual(path.read_bytes(), before)

    def test_drive_tree_exclusions_apply_to_preview_and_rebuild(self):
        self.write("local", b"test")
        data = self.preview("--drive", "archive:", "--strategy", "keep-local")
        self.cli("configure", "--exclude", "ARCHIVE:Photos", "--execute", "SAVE")
        blocked = self.cli("one-click", self.files, "--drive", "archive:", "--strategy", "keep-local")
        self.assertEqual(blocked["stats"]["drive"], 0)
        self.assertEqual(blocked["plan"]["actions"], [])
        self.commit_plan(data, error=True)
        self.assertFalse((self.state / "sessions").exists())
        self.command.reset_mock()
        self.assertIn("excluded", self.cli("scan", "--drive", "archive:Photos", error=True))
        self.command.assert_not_called()

    def test_drive_exclusions_respect_case_and_boundaries(self):
        self.write("local", b"test")
        data = self.preview(
            "--drive",
            "archive:",
            "--strategy",
            "keep-local",
            "--exclude",
            "archive:Photo",
            "--exclude",
            "archive:photos",
        )
        self.assertEqual(len(data["plan"]["actions"]), 1)
        self.assertEqual(self.cli("apply", data["file"])["approval"], data["approval"])

    def test_menu_can_exclude_a_whole_drive_before_scanning(self):
        with patch("builtins.input", side_effect=["7", str(self.second), ""]):
            result = self.cli("one-click", "--all-drives", "--customize", "--no-open")
        self.assertEqual(result["plan"]["roots"], [str(self.files)])
        self.assertFalse((self.state / "settings.json").exists())

    def test_local_only_and_folder_modes_do_not_invoke_rclone(self):
        with patch.object(picker, "choose_scope", return_value=("local", None, "all", "newest", False)):
            local = self.cli("one-click", "--choose", "--strategy", "quarantine")
        self.assertEqual(local["plan"]["policy"]["keep"], "newest")
        self.assertEqual(local["plan"]["roots"], self.roots)
        self.assertIsNone(local["plan"]["drive"])
        with (
            patch.object(picker, "choose_scope", return_value=("folder", None, "all", "local", False)),
            patch("dedup.__main__._choose_folder", return_value=str(self.files)),
        ):
            folder = self.cli("one-click", "--choose", "--strategy", "quarantine")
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

    def test_drive_only_from_launcher_and_verified_trash(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "pair"
        self.discover.return_value = ([], ["unavailable"])
        with patch.object(
            picker, "choose_scope", return_value=("drive", "archive:", "all", "local", False)
        ):
            data = self.cli("one-click", "--choose", "--strategy", "drive-duplicates")
        self.assertEqual(data["plan"]["roots"], [])
        self.assertEqual(data["stats"]["local"], 0)
        (row,) = data["plan"]["actions"]
        self.assertEqual(row["action"], "trash")
        self.assertNotEqual(row["target"]["identity"], row["survivor"]["identity"])
        self.assertEqual(self.commit_plan(data)["completed"], 1)

    def test_cross_storage_plans_ignore_unrelated_pairs_and_keep_preference(self):
        self.write("one", b"test")
        self.write("two", b"test")
        self.write("three", b"local")
        self.write("four", b"local")
        os.environ["DEDUP_DRIVE_FIXTURE"] = "pair"
        result = self.cli(
            "one-click",
            self.files,
            "--drive",
            "archive:",
            "--keep",
            "drive",
            "--strategy",
            "clean-drive",
        )
        totals = {r["strategy"]: r for r in result["comparison"]}
        for method, count in (
            ("keep-local", 2),
            ("keep-drive", 2),
            ("clean-drive", 2),
            ("drive-duplicates", 1),
            ("free-local", 2),
        ):
            self.assertEqual(totals[method]["bytes"], 4 * count)
            self.assertEqual(totals[method]["actions"], count)
        for row in result["plan"]["actions"]:
            self.assertEqual(row["survivor"]["source"], "local")
            self.assertEqual(row["target"]["source"], "drive")
        self.assertEqual(self.commit_plan(result)["completed"], 2)

    def test_strict_plan_reports_its_evidence_after_apply_without_repeating_the_flag(self):
        self.write("original.txt", b"test")
        result = self.preview("--strategy", "trash", "--drive", "archive:", "--sha256-only")
        checked = self.cli("apply", result["file"])
        self.assertTrue(checked["sha256_only"])
        self.assertEqual(checked["approval"], result["approval"])
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = main(
                ["apply", result["file"], "--execute", result["approval"], "--state", str(self.state)]
            )
        self.assertEqual(status, 0, err.getvalue())
        self.assertIn("Completed  1 action", out.getvalue())
        self.assertIn("SHA-256 only", out.getvalue())

    def test_strict_preview_skips_md5_only_matches_before_rebuilding_a_legacy_strategy(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "mixed-hashes"
        original = self.write("original.txt", b"test")
        self.write("notes.txt", b"notes")
        args = ("--strategy", "trash", "--drive", "archive:")
        legacy = self.preview(*args, name="legacy.json")
        self.assertEqual(len(legacy["plan"]["actions"]), 2)
        strict = self.preview(*args, "--sha256-only")
        self.assertEqual(strict["stats"]["skipped"], 1)
        self.assertIn("without SHA-256", strict["warnings"][0])
        (row,) = strict["plan"]["actions"]
        self.assertEqual(row["survivor"]["path"], str(original))
        self.assertEqual(self.cli("apply", strict["file"])["plan"], strict["plan"])

    def test_strict_apply_checks_only_the_separately_approved_selection(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "mixed-hashes"
        self.write("original.txt", b"test")
        self.write("notes.txt", b"notes")
        legacy = self.preview("--strategy", "trash", "--drive", "archive:")
        args = ("apply", legacy["file"], "--sha256-only")
        self.assertIn("MD5", self.cli(*args, error=True))
        self.assertIn("MD5", self.cli(*args, "--execute", legacy["approval"], error=True))
        groups = {g["evidence"]: g["id"] for g in legacy["groups"]}
        selection = self.root / "selection.json"
        args += ("--selection", str(selection))
        for evidence in ("md5", "sha256"):
            subset = dict(format="dedup-selection-1", plan=legacy["approval"], groups=[groups[evidence]])
            selection.write_text(json.dumps(subset), encoding="utf-8")
            if evidence == "md5":
                self.assertIn("MD5", self.cli(*args, error=True))
        checked = self.cli(*args)
        self.assertNotEqual(checked["approval"], legacy["approval"])
        self.assertIn("Approval", self.cli(*args, "--execute", legacy["approval"], error=True))
        self.assertEqual(self.cli("sessions")["journals"], [])
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = main([*args, "--execute", checked["approval"], "--state", str(self.state)])
        self.assertEqual(status, 0, err.getvalue())
        self.assertIn("Completed  1 action", out.getvalue())
        self.assertIn(str(selection), out.getvalue())

    def test_inverse_quarantine_and_restore(self):
        local = self.write("test", b"test")
        html = self.root / "plan.html"
        data = self.preview("--strategy", "keep-drive", "--drive", "archive:", "--report", html)
        meta = json.loads(html.read_text(encoding="utf8").split('id="scan">')[1].split("</script>")[0])
        self.assertEqual(meta["groups"][0]["entries"][0]["source"], "drive")
        self.assertEqual(meta["groups"][0]["entries"][1]["decision"], "quarantine")
        result = self.commit_plan(data)
        self.assertFalse(local.exists())
        self.cli("restore", result["journal"], "--execute", "RESTORE")
        self.assertEqual(local.read_bytes(), b"test")

    def test_permanent_local_requires_stable_remote_and_explicit_approval(self):
        local = self.write("original", b"test")
        unrelated = self.write("other", b"none")
        data = self.preview("--strategy", "free-local", "--drive", "archive:")
        self.assertEqual(data["plan"]["actions"][0]["action"], "delete")
        self.cli("apply", data["file"])
        with patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="changed"):
            self.commit_plan(data, error=True)
        self.assertEqual(local.read_bytes(), b"test")
        result = self.commit_plan(data)
        self.assertFalse(local.exists())
        self.assertTrue(unrelated.exists())
        self.assertEqual(self.cli("restore", result["journal"])["items"], [])

    def test_free_local_checks_every_owner_before_deleting_any_file(self):
        files = [self.write("first", b"large"), self.write("second", b"tiny")]
        cloud = [
            Entry(
                "archive:" + p.name,
                p.stat().st_size,
                1,
                p.name,
                source="drive",
                sha256=hashlib.sha256(p.read_bytes()).hexdigest(),
            )
            for p in files
        ]

        def verify(entry, *, owned=False):
            if owned and entry.identity == "second":
                raise ValueError("ownership lost")

        with (
            patch.object(drive.Drive, "inventory", return_value=cloud),
            patch.object(drive.Drive, "verify", side_effect=verify),
        ):
            data = self.preview("--strategy", "free-local", "--drive", "archive:")
            self.assertEqual(len(data["plan"]["actions"]), 2)
            self.assertIn("ownership lost", self.commit_plan(data, error=True))
            self.assertTrue(all(p.exists() for p in files))
            self.assertFalse((self.state / "sessions").exists())
            self.cli("apply", data["file"], error=True)

    def test_owner_lost_after_preflight_still_blocks_deletion(self):
        local = self.write("original", b"test")
        data = self.preview("--strategy", "free-local", "--drive", "archive:")
        with patch.object(
            drive.Drive, "verify", side_effect=[None, ValueError("owner changed")]
        ) as verify:
            self.assertIn("owner changed", self.commit_plan(data, error=True))
        self.assertEqual([call.kwargs for call in verify.call_args_list], [{"owned": True}] * 2)
        self.assertEqual(local.read_bytes(), b"test")

    def test_shared_remote_cannot_authorize_local_deletion(self):
        local = self.write("original", b"test")
        os.environ["DEDUP_DRIVE_FIXTURE"] = "shared"
        data = self.preview("--strategy", "free-local", "--drive", "archive:")
        self.assertIn("ownership", self.commit_plan(data, error=True))
        self.assertEqual(local.read_bytes(), b"test")

    def test_folder_drive_picker_limits_local_scope(self):
        self.write("original", b"test")
        with (
            patch.object(
                picker, "choose_scope", return_value=("folder-drive", "archive:", "all", "local", False)
            ),
            patch("dedup.__main__._choose_folder", return_value=str(self.files)),
        ):
            data = self.cli("one-click", "--choose", "--strategy", "keep-local")
        self.assertEqual(data["plan"]["roots"], [str(self.files)])
        self.assertEqual(len(data["plan"]["actions"]), 1)

    def test_interrupted_delete_can_restore_stage(self):
        local = self.write("original", b"test")
        data = self.preview("--strategy", "free-local", "--drive", "archive:")
        with patch("dedup.filesystem.discard", side_effect=OSError("interrupted")):
            self.commit_plan(data, error=True)
        (journal,) = self.cli("sessions")["journals"]
        self.cli("restore", journal, "--execute", "RESTORE")
        self.assertEqual(local.read_bytes(), b"test")

    def test_drive_trash_requires_approval_and_respects_protection(self):
        original = self.write("original.txt", b"test")
        for strategy in ("trash", "smart-trash", "keep-local", "clean-drive"):
            result = self.cli("one-click", self.files, "--drive", "archive:", "--strategy", strategy)
            (action,) = result["plan"]["actions"]
            self.assertEqual(action["action"], "trash")
            self.assertEqual(action["survivor"]["path"], str(original))
            self.assertEqual(action["target"]["source"], "drive")
            protected = self.cli(
                "one-click",
                self.files,
                "--drive",
                "archive:",
                "--strategy",
                strategy,
                "--protect",
                "archive:",
            )
            self.assertEqual(protected["plan"]["actions"], [])
        self.assertFalse((self.state / "sessions").exists())


class GuidedReview(Sandbox):
    def setUp(self):
        super().setUp()
        self.original = self.write("original.txt")
        self.copy = self.write("duplicate.txt")
        self.enterContext(patch("webbrowser.open", return_value=True))
        self.enterContext(patch("dedup.filesystem.local_drives", return_value=([str(self.files)], [])))
        self.enterContext(
            patch.object(picker, "choose_scope", return_value=("local", None, "all", "local", False))
        )
        self.choose = self.enterContext(
            patch.object(picker, "choose_strategy", return_value=("quarantine", False))
        )
        self.confirm = self.enterContext(patch.object(picker, "confirm_plan", return_value=None))
        self.done = self.enterContext(patch.object(picker, "show_result"))

    def launch(self, *args, status=0):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = main(
                [
                    "one-click",
                    "--choose",
                    "--summary",
                    "--state",
                    str(self.state),
                    "--protect",
                    str(self.original),
                    *args,
                ]
            )
        self.assertEqual(code, status, err.getvalue())
        return err.getvalue()

    def test_explicit_approval_applies_and_quarantine_can_be_restored(self):
        def approve(data):
            self.assertTrue(self.copy.exists())
            self.assertTrue(all(Path(p).is_file() for p in data["reports"]))
            return data["approval"]

        self.confirm.side_effect = approve
        self.launch()
        self.choose.assert_called_once()
        self.confirm.assert_called_once()
        self.done.assert_called_once()
        result = self.done.call_args.args[0]
        self.assertEqual(result["completed"], 1)
        self.assertFalse(self.copy.exists())
        self.cli("restore", result["journal"], "--execute", "RESTORE")
        self.assertEqual(self.original.read_bytes(), self.copy.read_bytes())

    def test_cancel_wrong_hash_and_preview_flags_cannot_apply(self):
        self.launch()
        self.confirm.assert_called_once()
        self.confirm.return_value = "wrong"
        self.assertIn("Approval", self.launch(status=1))
        self.confirm.reset_mock()
        self.launch("--no-open")
        self.launch("--json")
        self.confirm.assert_not_called()
        self.done.assert_not_called()
        self.assertTrue(self.copy.exists())
        self.assertFalse((self.state / "sessions").exists())

    def test_saved_plan_or_file_drift_blocks_apply(self):
        def tamper(data):
            Path(data["file"]).write_text("{}", encoding="utf-8")
            return data["approval"]

        def edit_copy(data):
            self.copy.write_bytes(b"edited")
            return data["approval"]

        self.confirm.side_effect = tamper
        self.assertIn("Approval", self.launch(status=1))
        self.confirm.side_effect = edit_copy
        self.assertIn("plan has changed", self.launch(status=1))
        self.assertEqual(self.copy.read_bytes(), b"edited")
        self.assertTrue(self.original.exists())
        self.done.assert_not_called()
        self.assertFalse((self.state / "sessions").exists())

    def test_report_only_exports_matches_without_a_plan_or_approval(self):
        self.choose.return_value = ("report-only", False)
        self.launch()
        self.confirm.assert_not_called()
        (bundle,) = (self.state / "reviews").iterdir()
        self.assertEqual({p.name for p in bundle.iterdir()}, {"matches.csv", "report.html"})
        self.assertIn(str(self.copy), (bundle / "matches.csv").read_text(encoding="utf-8"))
        html = (bundle / "report.html").read_text(encoding="utf-8")
        payload = json.loads(html.split('id="scan">')[1].split("</script>")[0])
        self.assertEqual(payload["scope"]["roots"], [str(self.files)])
        self.assertNotIn("plan", payload)
        self.assertNotIn("approval", payload)
        self.cli("one-click", self.files, "--review", "--strategy", "report-only", error=True)

    def test_manual_choices_reach_plan_csv_and_explorer(self):
        self.write("third.txt")
        with patch("builtins.input", return_value="2 1"):
            result = self.cli("one-click", self.files, "--strategy", "smart-quarantine", "--review")
        self.assertEqual(result["plan"]["strategy"], "smart-quarantine")
        (action,) = result["plan"]["actions"]
        html, csv = map(Path, result["reports"])
        self.assertIn(action["target"]["path"], csv.read_text(encoding="utf-8"))
        payload = json.loads(
            html.read_text(encoding="utf-8").split('id="scan">')[1].split("</script>")[0]
        )
        entries = payload["groups"][0]["entries"]
        self.assertEqual(entries[0]["path"], action["survivor"]["path"])
        self.assertEqual([e["decision"] for e in entries], ["keep", action["action"], "unchanged"])
        self.assertEqual(self.cli("apply", result["file"])["approval"], result["approval"])
        self.confirm.assert_not_called()


class ScopePicker(unittest.TestCase):
    def dialog(self, show, click):
        try:
            import tkinter as tk
        except ImportError:
            self.skipTest("Tk is optional")
        try:
            window = tk.Tk()
        except tk.TclError:
            self.skipTest("Tk display unavailable")
        # Collect Tk mocks and their callback cycles on the GUI thread before
        # a later scan worker can trigger Python 3.14 Tcl finalization.
        self.addCleanup(gc.collect)
        window.withdraw()
        errors = []

        def simulate():
            try:
                (panel,) = window.winfo_children()
                click(panel)
            except Exception as exc:
                errors.append(exc)
            finally:
                window.quit()

        window.after(0, simulate)
        with patch.object(tk, "Tk", return_value=window), patch.object(window, "deiconify"):
            result = show()
        if errors:
            raise errors[0]
        return result

    def interact(self, profiles, click):
        def simulate(panel):
            widgets = panel.winfo_children()
            buttons = {w["text"]: w for w in widgets if w.winfo_class() in ("TButton", "TRadiobutton")}
            (combo,) = [w for w in widgets if w.winfo_class() == "TCombobox"]
            click(buttons, combo)

        return self.dialog(lambda: picker.choose_scope(["C:\\", "D:\\"], profiles), simulate)

    def test_cloud_picker_modes(self):
        for label, mode in (
            ("Google Drive only", "drive"),
            ("One folder + Google Drive", "folder-drive"),
        ):

            def select(buttons, combo, label=label):
                buttons[label].invoke()
                buttons["Choose folder…"].invoke()

            self.assertEqual(
                self.interact(lambda: ["archive:"], select), (mode, "archive:", "all", "local", False)
            )

    def test_only_profile_is_ready_to_scan(self):
        def select(buttons, combo):
            buttons["All local drives + Google Drive"].invoke()
            self.assertEqual(combo.get(), "archive:")
            start = buttons["Choose folder…"]
            self.assertEqual(start["text"], "Start scan")
            start.invoke()

        self.assertEqual(
            self.interact(lambda: ["archive:"], select), ("mixed", "archive:", "all", "local", False)
        )

    def test_sha256_switch_available_for_drive(self):
        def select(buttons, combo):
            toggle = next(w for w in combo.master.winfo_children() if w.winfo_class() == "TCheckbutton")
            self.assertTrue(toggle.instate(["disabled"]))
            buttons["Google Drive only"].invoke()
            toggle.invoke()
            buttons["Choose folder…"].invoke()

        self.assertEqual(
            self.interact(lambda: ["archive:"], select), ("drive", "archive:", "all", "local", True)
        )

    def test_multiple_file_families(self):
        def select(buttons, combo):
            menu_button = next(
                w for w in combo.master.winfo_children() if w.winfo_class() == "TMenubutton"
            )
            menu = menu_button.nametowidget(menu_button["menu"])
            menu.invoke("Videos")
            menu.invoke("Plain text and notes")
            frame = next(w for w in combo.master.winfo_children() if w.winfo_class() == "TLabelframe")
            frame.winfo_children()[0].current(3)
            buttons["Choose folder…"].invoke()

        self.assertEqual(
            self.interact(lambda: [], select), ("folder", None, "video,text", "newest", False)
        )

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

        self.assertEqual(
            self.interact(profiles, select), ("mixed", "account two:", "all", "local", False)
        )

    def test_missing_profile_blocks_combined_scan_but_allows_local_choice(self):
        def select(buttons, combo):
            buttons["All local drives + Google Drive"].invoke()
            start = buttons["Choose folder…"]
            self.assertTrue(start.instate(["disabled"]))
            buttons["All local drives"].invoke()
            start.invoke()

        for profiles in (Mock(return_value=[]), Mock(side_effect=OSError("rclone missing"))):
            self.assertEqual(self.interact(profiles, select), ("local", None, "all", "local", False))

    def test_strategy_dialog_warns_and_suggests_report_when_drive_is_kept(self):
        remote = Entry("archive:photo", 4, 0, "ID", source="drive", md5="a" * 32)
        local = Entry("photo", 4, 0, "1:2", md5=remote.md5)
        group = Group("pair", (remote, local), "md5", "mixed", 4)
        scan = Scan([group], {"drive": 1, "skipped": 0}, [])

        def show():
            return picker.choose_strategy(scan, plan.compare(scan.groups), "drive", False)

        def select(panel):
            table, buttons = [w for w in panel.winfo_children() if w.winfo_class() == "TFrame"]
            options = {
                w["value"]: w for w in table.winfo_children() if w.winfo_class() == "TRadiobutton"
            }
            self.assertTrue(options["report-only"].instate(["selected"]))
            options["quarantine"].invoke()
            labels = " ".join(w["text"] for w in panel.winfo_children() if w.winfo_class() == "TLabel")
            self.assertIn("last local copy", labels)
            self.assertIn("MD5", labels)
            next(w for w in panel.winfo_children() if w.winfo_class() == "TCheckbutton").invoke()
            buttons.winfo_children()[0].invoke()

        self.assertEqual(self.dialog(show, select), ("quarantine", True))
        self.assertEqual(self.dialog(show, lambda panel: None), ("report-only", False))

    def test_confirmation_displays_exact_pairs_and_requires_the_entire_hash(self):
        entry = dict(source="local", sha256="a" * 64, peers=[])
        actions = [
            dict(
                action="quarantine",
                target=dict(entry, path=f"target-{i}"),
                survivor=dict(entry, path="survivor"),
            )
            for i in range(21)
        ]
        data = {"plan": {"actions": actions}, "approval": "b" * 64}

        def select(panel):
            widgets = panel.winfo_children()
            field = next(w for w in widgets if w.winfo_class() == "TEntry")
            button = next(w for w in widgets if w.winfo_class() == "TButton" and "apply" in w["text"])
            navigation, body = [w for w in widgets if w.winfo_class() == "TFrame"]
            text = next(w for w in body.winfo_children() if w.winfo_class() == "Text")
            self.assertIn("Keep  survivor", text.get("1.0", "end"))
            next(w for w in navigation.winfo_children() if w["text"] == "Next").invoke()
            self.assertIn("target-20", text.get("1.0", "end"))
            field.insert(0, data["approval"][:-1])
            self.assertTrue(button.instate(["disabled"]))
            field.insert("end", "b")
            self.assertFalse(button.instate(["disabled"]))
            button.invoke()

        self.assertEqual(self.dialog(lambda: picker.confirm_plan(data), select), data["approval"])
        self.assertIsNone(self.dialog(lambda: picker.confirm_plan(data), lambda panel: None))
