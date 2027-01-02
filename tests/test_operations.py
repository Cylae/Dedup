"""Live operations on disposable data, interrupted journals and adversarial state changes."""

import json
import os
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from dedup import execute, journal, plan, trees
from dedup.scan import Scanner
from dedup.storage import Policy, encode, locked
from tests.support import Sandbox


class Execution(Sandbox):
    def setUp(self):
        super().setUp()
        self.a = self.write("original")
        self.b = self.write("copy")
        self.policy = Policy(0, protect=(str(self.a),))

    def rows(self):
        scan = Scanner(self.state, self.policy).run([self.files])
        return plan.actions(scan.groups, "quarantine")

    def test_exported_selection_has_a_separate_approval_and_only_moves_matching_groups(self):
        self.write("longer1", b"other pair")
        self.write("longer2", b"other pair")
        plan_data = self.preview()
        first, second = plan_data["plan"]["actions"]
        selection = self.root / "selection.json"
        request = {
            "format": "dedup-selection-1",
            "plan": plan_data["approval"],
            "groups": [first["group"]],
        }
        selection.write_bytes(encode(request))
        args = ("apply", plan_data["file"], "--selection", selection)
        subset = self.cli(*args)
        self.assertEqual(subset["plan"]["actions"], [first])
        self.assertEqual(
            subset["impact"], {"quarantine": {"actions": 1, "bytes": first["target"]["size"]}}
        )
        self.assertNotEqual(subset["approval"], plan_data["approval"])
        self.cli(*args, "--execute", plan_data["approval"], error=True)
        self.cli("apply", plan_data["file"], "--execute", subset["approval"], error=True)
        selection.write_bytes(encode(dict(request, groups=[second["group"]])))
        self.cli(*args, "--execute", subset["approval"], error=True)
        selection.write_bytes(encode(request))
        applied = self.cli(*args, "--execute", subset["approval"])
        self.assertEqual(applied["completed"], 1)
        self.assertEqual(applied["impact"], subset["impact"])
        self.assertFalse(Path(first["target"]["path"]).exists())
        self.assertTrue(Path(second["target"]["path"]).exists())

    def test_invalid_selection_fails_closed(self):
        data = self.preview()
        key = data["plan"]["actions"][0]["group"]
        selection = self.root / "selection.json"
        for groups in ([], [key, key], [key, "unknown"], [{}], "any"):
            selection.write_bytes(
                encode({"format": "dedup-selection-1", "plan": data["approval"], "groups": groups})
            )
            self.cli("apply", data["file"], "--selection", selection, error=True)
        with self.assertRaises(ValueError):
            plan.selection(
                {"format": "dedup-selection-1", "plan": "other", "groups": [key]}, data["approval"]
            )
        self.assertFalse((self.state / "sessions").exists())

    def test_late_unusable_vault_blocks_entire_batch_before_journal(self):
        other = self.write("sub/other")
        data = self.preview("--protect", self.a)
        self.assertEqual(len(data["plan"]["actions"]), 2)
        (other.parent / ".dedup-quarantine").write_bytes(b"occupied")
        self.commit_plan(data, error=True)
        self.assertTrue(self.b.exists() and other.exists())
        self.assertFalse((self.state / "sessions").exists())
        self.cli("apply", data["file"], error=True)

    def test_batch_conflict_prevents_any_mutation(self):
        self.write("another")
        first, second = self.rows()
        for bad in (first, replace(second, survivor=first.target)):
            with self.assertRaises(ValueError):
                execute.apply([first, bad], self.state, self.policy, None, allow_peers=False)
        self.assertFalse(self.state.exists())
        self.assertTrue(self.b.exists())

    def test_tampered_plan_cannot_be_authorized_by_changing_its_approval(self):
        data = self.preview()
        data["plan"]["actions"][0]["target"]["path"] = str(self.root / "other")
        Path(data["file"]).write_bytes(encode(data["plan"]))
        data["approval"] = plan.approval(data["plan"])
        self.assertIn("changed", self.commit_plan(data, error=True))
        self.assertFalse((self.state / "sessions").exists())
        self.assertTrue(self.b.exists())

    def test_replan_checks_new_protections_and_extra_targets(self):
        data = self.preview("--protect", self.a)
        extra = self.write("a third")
        self.commit_plan(data, error=True)
        extra.unlink()
        self.cli("configure", "--protect", self.b, "--execute", "SAVE")
        self.commit_plan(data, error=True)
        self.assertFalse((self.state / "sessions").exists())
        self.assertTrue(self.a.exists() and self.b.exists())

    def test_fresh_verification_does_not_trust_matching_times(self):
        rows = self.rows()
        stamp = self.a.stat()
        self.a.write_bytes(b"DIFFERENT")
        os.utime(self.a, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        with self.assertRaisesRegex(RuntimeError, "Content changed"):
            execute.apply(rows, self.state, self.policy, None, allow_peers=False)
        self.assertEqual(self.b.read_bytes(), b"duplicate")

    def test_new_hardlink_blocks_a_reviewed_target(self):
        rows = self.rows()
        (self.files / "extra").hardlink_to(self.b)
        with self.assertRaisesRegex(RuntimeError, "names changed"):
            execute.apply(rows, self.state, self.policy, None, allow_peers=False)
        self.assertTrue(self.b.exists())

    def test_capture_multiple_hardlink_names_and_restore_each(self):
        alias = self.files / "also"
        alias.hardlink_to(self.b)
        self.assertFalse(self.preview("--protect", self.a)["plan"]["actions"])
        data = self.preview("--protect", self.a, "--allow-peers", name="peers.json")
        self.assertEqual(len(data["plan"]["actions"]), 1)
        result = self.commit_plan(data)
        self.assertFalse(alias.exists() or self.b.exists())
        rows = self.cli("restore", result["journal"], "--execute", "RESTORE")["items"]
        self.assertEqual([r["status"] for r in rows], ["restored", "restored"])
        self.assertTrue(alias.samefile(self.b))
        self.assertFalse(alias.samefile(self.a))

    def test_hardlink_swap_shared_data_and_no_restore_for_committed_links(self):
        third = self.write("third")
        data = self.preview("--strategy", "hardlink")
        result = self.commit_plan(data)
        self.assertEqual(result["completed"], 2)
        self.assertTrue(self.a.samefile(self.b) and self.b.samefile(third))
        self.assertEqual(self.b.stat().st_nlink, 3)
        self.assertFalse(self.cli("restore", result["journal"])["items"])

    def test_protected_canonical_blocks_linking(self):
        data = self.preview("--strategy", "smart-quarantine", "--protect", self.a)
        self.assertEqual(data["plan"]["actions"][0]["action"], "quarantine")

    def test_failed_link_creation_rolls_the_original_back(self):
        data = self.preview("--strategy", "hardlink")
        original_ids = (self.a.stat().st_ino, self.b.stat().st_ino)
        with patch("dedup.execute.os.link", side_effect=OSError("injected")):
            self.assertIn("injected", self.commit_plan(data, error=True))
        self.assertEqual((self.a.stat().st_ino, self.b.stat().st_ino), original_ids)

    def test_backup_survives_collision_during_link_creation(self):
        data = self.preview("--strategy", "hardlink")

        def collision(survivor, target):
            target.write_bytes(b"another writer")
            raise FileExistsError("race")

        with patch("dedup.execute.os.link", side_effect=collision):
            self.commit_plan(data, error=True)
        (path,) = self.cli("sessions")["journals"]
        (row,) = self.cli("restore", path)["items"]
        self.assertEqual(row["status"], "collision")
        alternate = self.root / "rescued"
        self.cli("restore", path, "--id", row["id"], "--to", alternate, "--execute", "RESTORE")
        self.assertEqual(Path(row["source"]).read_bytes(), b"another writer")
        self.assertEqual(alternate.read_bytes(), b"duplicate")

    def test_multirow_partial_failure_includes_recovery_path(self):
        self.write("third")
        data = self.preview("--protect", self.a)
        original = execute.fs.rename
        count = 0

        def fail_second(source, destination):
            nonlocal count
            count += 1
            if count == 2:
                raise OSError("second failed")
            original(source, destination)

        with patch("dedup.execute.fs.rename", side_effect=fail_second):
            message = self.commit_plan(data, error=True)
        (path,) = self.cli("sessions")["journals"]
        self.assertIn(path, message)
        rows = self.cli("restore", path)["items"]
        self.assertEqual({r["status"] for r in rows}, {"ready", "unavailable"})
        self.cli("restore", path, "--execute", "RESTORE")
        self.assertEqual(sum(f.is_file() for f in self.files.iterdir()), 3)

    def test_failed_intent_write_never_moves_data(self):
        data = self.preview("--protect", self.a)
        with patch.object(journal.Journal, "_write", side_effect=OSError("disk full")):
            self.assertIn("disk full", self.commit_plan(data, error=True))
        self.assertTrue(self.b.is_file())


class Sessions(Sandbox):
    def test_missing_directory_is_empty_but_a_blocking_file_is_an_error(self):
        self.assertEqual(self.cli("sessions", "--details"), {"journals": [], "details": []})
        self.state.mkdir()
        (self.state / "sessions").write_bytes(b"occupied")
        for flags in ((), ("--details",)):
            with self.subTest(flags=flags):
                self.assertIn("sessions", self.cli("sessions", *flags, error=True))

    def test_denied_directory_listing_does_not_report_zero_sessions(self):
        (self.state / "sessions").mkdir(parents=True)
        # pathlib's directory listing primitive varies by Python version.
        with (
            patch("os.scandir", side_effect=PermissionError("listing denied")),
            patch("os.listdir", side_effect=PermissionError("listing denied")),
        ):
            self.assertIn("listing denied", self.cli("sessions", "--details", error=True))


class Recovery(Sandbox):
    def setUp(self):
        super().setUp()
        self.a = self.write("a")
        self.b = self.write("b")
        result = self.commit_plan(self.preview("--protect", self.a))
        self.log = Path(result["journal"])
        (self.row,) = self.cli("restore", self.log)["items"]
        self.backup = Path(self.row["staged"])

    def test_sessions_distinguish_completed_uncertain_and_invalid_journals(self):
        broken = self.log.with_name("broken.jsonl")
        broken.write_bytes(b"bad\n")
        interrupted = self.log.with_name("interrupted.jsonl")
        interrupted.write_bytes(self.log.read_bytes().splitlines(keepends=True)[0])
        self.log.with_name("notes.txt").write_bytes(b"ignored")
        details = self.cli("sessions", "--details")["details"]
        rows = {Path(row["path"]): row for row in details}
        self.assertEqual(set(rows), {self.log, interrupted, broken})
        self.assertIn("error", rows[broken])
        for path, completed, uncertain in ((self.log, 1, 0), (interrupted, 0, 1)):
            self.assertEqual(rows[path]["completed"], completed)
            self.assertEqual(rows[path]["uncertain"], uncertain)
            self.assertEqual(rows[path]["recovery_candidates"], 1)
            self.assertEqual(rows[path]["actions"], {"quarantine": 1})

    def test_crash_between_rename_and_acknowledgement(self):
        first, _ = self.log.read_bytes().splitlines()
        self.log.write_bytes(first + b"\n" + b"\xff" * 100000)
        (row,) = self.cli("restore", self.log, "--execute", "RESTORE")["items"]
        self.assertEqual((row["phase"], row["status"]), ("intent", "restored"))
        self.assertEqual(self.a.read_bytes(), self.b.read_bytes())

    def test_corrupt_or_contradictory_record_blocks_every_restore(self):
        original = self.log.read_bytes()
        first, last = original.splitlines(keepends=True)
        forged = json.loads(first)
        forged["source"] = str(self.root / "other")
        for data in [
            original + b"bad\n",
            first + first,
            last,
            original + last,
            encode(forged) + b"\n" + last,
        ]:
            self.log.write_bytes(data)
            self.cli("restore", self.log, "--execute", "RESTORE", error=True)
            self.assertTrue(self.backup.exists())

    def test_summary_checks_the_entire_journal_with_a_torn_final_outcome(self):
        intent, done = map(json.loads, self.log.read_bytes().splitlines())
        actions = ("quarantine", "migrate", "drivefs", "trash", "delete", "hardlink", "restore")
        with self.log.open("wb") as stream:
            for n in range(1, 3502):
                op = f"{n:032x}"
                row = dict(intent, id=op, action=actions[n % len(actions)] if n <= 3500 else "delete")
                del row["proof"]
                proof = journal._proof(row)
                stream.write(encode(dict(row, proof=proof)) + b"\n")
                stream.write(encode(dict(done, id=op, proof=proof)) + (b"\n" if n <= 3500 else b""))
        with patch.object(journal, "read", side_effect=AssertionError("Must stream the summary")):
            result = journal.session_summary(self.log)
        self.assertEqual(result["completed"], 3500)
        self.assertEqual(result["uncertain"], 1)
        self.assertEqual(result["recovery_candidates"], 1501)
        self.assertEqual(result["actions"], {a: 500 + (a == "delete") for a in actions})
        with self.log.open("ab") as stream:
            stream.write(b"\n" + encode(intent) + b"\n" + encode(done) + b"\n" + encode(intent) + b"\n")
        with self.assertRaises(ValueError):
            journal.session_summary(self.log)

    def test_hardlinked_journals_are_rejected(self):
        alias = self.root / "unrelated"
        alias.hardlink_to(self.log)
        before = alias.read_bytes()
        self.cli("restore", self.log, "--execute", "RESTORE", error=True)
        self.assertEqual(alias.read_bytes(), before)

    def test_unknown_or_repeated_ids_are_rejected_before_restore(self):
        for other in (self.row["id"], "unknown", ""):
            self.cli(
                "restore",
                self.log,
                "--id",
                self.row["id"],
                "--id",
                other,
                "--execute",
                "RESTORE",
                error=True,
            )
            self.assertFalse(self.b.exists())

    def test_verified_alternate_restore_preserves_occupant(self):
        self.b.write_bytes(b"someone else")
        self.assertEqual(self.cli("restore", self.log)["items"][0]["status"], "collision")
        alternate = self.root / "new folder" / "alternate"
        self.cli("restore", self.log, "--to", alternate, error=True)
        self.cli(
            "restore",
            self.log,
            "--id",
            self.row["id"],
            "--to",
            self.state / "other",
            "--execute",
            "RESTORE",
            error=True,
        )
        self.cli("restore", self.log, "--id", self.row["id"], "--to", alternate, "--execute", "RESTORE")
        self.assertEqual(self.b.read_bytes(), b"someone else")
        self.assertEqual(alternate.read_bytes(), b"duplicate")
        self.assertEqual(self.cli("restore", self.log)["items"][0]["status"], "unavailable")

    def test_restore_to_excluded_extension_refuses_to_move_staged_data(self):
        self.cli("configure", "--exclude-ext", "tmp", "--execute", "SAVE")
        dest = self.root / "other.TMP"
        args = ("restore", self.log, "--to", dest, "--id", self.row["id"])
        self.assertEqual(self.cli(*args)["items"][0]["status"], "rejected")
        self.cli(*args, "--execute", "RESTORE", error=True)
        self.assertFalse(dest.exists())
        self.assertTrue(self.backup.exists())

    def test_tampered_entry_never_moves(self):
        self.backup.write_bytes(b"DIFFERENT")
        result = self.cli("restore", self.log)
        self.assertEqual(result["items"][0]["status"], "rejected")
        self.cli("restore", self.log, "--id", self.row["id"], "--execute", "RESTORE", error=True)
        self.assertFalse(self.b.exists())

    def test_restore_does_not_move_explicitly_protected_quarantine(self):
        self.cli("configure", "--protect", self.backup, "--execute", "SAVE")
        (row,) = self.cli("restore", self.log, "--execute", "RESTORE")["items"]
        self.assertEqual(row["status"], "rejected")
        self.assertTrue(self.backup.exists())
        self.assertFalse(self.b.exists())

    def test_only_empty_vault_permits_migration(self):
        self.cli("migrate", self.files, self.root / "new", error=True)
        self.cli("restore", self.log, "--execute", "RESTORE")
        self.cli("migrate", self.files, self.root / "new")


class Directories(Sandbox):
    def setUp(self):
        super().setUp()
        self.source = self.write("nested/child")
        (self.files / "empty").mkdir()
        self.dest = self.root / "new folder" / "copy"

    def test_live_migration_preserves_empty_dirs_and_is_reversible(self):
        info = self.cli("migrate", self.files, self.dest)
        self.assertTrue(info["dry_run"])
        self.assertFalse(self.dest.exists() or self.state.exists())
        result = self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE")
        self.assertTrue((self.dest / "empty").is_dir())
        self.assertFalse(self.files.exists())
        self.assertEqual(trees.measure(self.dest).digest, result["sha256"])
        self.cli("restore", result["journal"], "--execute", "RESTORE")
        self.assertTrue(self.source.exists())
        self.assertFalse((self.dest / "nested/child").samefile(self.source))

    def test_directory_restore_rechecks_new_descendant_exclusion(self):
        result = self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE")
        self.cli("configure", "--exclude", self.source, "--execute", "SAVE")
        preview = self.cli("restore", result["journal"])
        self.assertEqual(preview["items"][0]["status"], "rejected")
        self.cli("restore", result["journal"], "--execute", "RESTORE")
        self.assertFalse(self.files.exists())

    def test_directory_restore_checks_exclusions_inside_the_staged_tree(self):
        result = self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE")
        (item,) = self.cli("restore", result["journal"])["items"]
        staged = Path(item["staged"]) / "nested" / "child"
        self.cli("configure", "--exclude", staged, "--execute", "SAVE")
        (row,) = self.cli("restore", result["journal"], "--execute", "RESTORE")["items"]
        self.assertEqual(row["status"], "rejected")
        self.assertEqual(staged.read_bytes(), b"duplicate")

    def test_migration_does_not_move_excluded_extensions(self):
        hidden = self.write("nested/private.tmp", b"private")
        self.cli("configure", "--exclude-ext", "tmp", "--execute", "SAVE")
        self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE", error=True)
        self.assertFalse(self.dest.exists())
        self.assertTrue(hidden.exists())

    def test_verification_failure_leaves_source(self):
        copy = trees.shutil.copystat

        def corrupt(src, dst, **kwargs):
            copy(src, dst, **kwargs)
            dst.write_bytes(b"DIFFERENT")

        with patch.object(trees.shutil, "copystat", side_effect=corrupt):
            self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE", error=True)
        self.assertEqual(self.source.read_bytes(), b"duplicate")

    def test_refuses_overlap_protected_contents_and_existing_destinations(self):
        self.cli("migrate", self.files, self.files / "nested/other", error=True)
        self.cli("migrate", self.files, self.root, error=True)
        self.cli("configure", "--protect", self.source, "--execute", "SAVE")
        self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE", error=True)
        self.assertFalse(self.dest.exists())

    def test_hardlink_peer_makes_plain_copy_ineligible(self):
        (self.root / "other").hardlink_to(self.source)
        self.cli("migrate", self.files, self.dest, error=True)

    def test_reserved_staging_directory_is_checked_before_copy(self):
        self.cli("configure", "--exclude", self.root / ".dedup-quarantine", "--execute", "SAVE")
        self.cli("migrate", self.files, self.dest, "--execute", "MIGRATE", error=True)
        self.assertFalse(self.dest.exists())

    def test_cache_explicit_diagnostics_never_authorize_purge(self):
        file = self.write("123/content_cache/log")
        status = self.cli("drivefs", "--root", self.files)
        self.assertEqual(status["caches"][0]["bytes"], 9)
        self.cli("drivefs", "--root", self.files, "--execute", "PURGE", error=True)
        self.assertTrue(file.exists())

    def test_cache_quarantine_and_recovery_with_simulated_client(self):
        file = self.write("123/content_cache/live")
        with (
            patch("dedup.drivefs.discover", return_value=[file.parent]),
            patch("dedup.drivefs.ensure_stopped") as stopped,
        ):
            stopped.side_effect = ValueError("running")
            self.cli("drivefs", "--execute", "PURGE", error=True)
            self.assertTrue(file.exists())
            stopped.side_effect = None
            result = self.cli("drivefs", "--execute", "PURGE")
            self.assertFalse(file.exists())
            self.cli("restore", result["journal"], "--execute", "RESTORE")
            self.assertTrue(file.exists())
            self.assertGreaterEqual(stopped.call_count, 4)

    def test_competing_writer_cannot_change_configuration(self):
        with locked(self.state):
            self.cli("configure", "--keep", "drive", "--execute", "SAVE", error=True)
        self.assertFalse((self.state / "settings.json").exists())
