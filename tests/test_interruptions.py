"""Exercise abrupt process termination and collisions on actual local files."""

import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from dedup import drive, execute, filesystem, journal
from dedup.storage import locked
from tests.support import ROOT, Sandbox

# Deliberately skip context-manager cleanup to emulate a killed application.
CRASH = """
import os,sys
from dedup import drive, filesystem, journal
from dedup.__main__ import main
where=sys.argv[1]
rename=filesystem.rename
write=journal.Journal._write
remove=filesystem.discard
drive._command=lambda *_: (sys.executable,"-B","-I","tests/fixtures/fake_rclone.py")

def move(source,dest):
    rename(source,dest)
    if where=='renamed':
        os._exit(79)

def log(self,row):
    write(self,row)
    if row['phase']==where:
        os._exit(79)

def discard(path):
    if where=="discarded":
        remove(path)
    os._exit(79)

filesystem.rename=move
filesystem.discard=discard
journal.Journal._write=log
sys.exit(main(sys.argv[2:]))
"""


class Termination(Sandbox):
    def setUp(self):
        super().setUp()
        self.original = self.write("a")
        self.copy = self.write("b")

    def crash(self, phase, *args):
        process = subprocess.run(
            [sys.executable, "-B", "-c", CRASH, phase, *args, "--state", self.state],
            capture_output=True,
            cwd=ROOT,
            timeout=30,
        )
        self.assertEqual(process.returncode, 79, process.stderr.decode(errors="replace"))
        with locked(self.state):
            pass

    def interrupted(self, phase, strategy="quarantine"):
        data = self.preview("--strategy", strategy, "--keep", "shortest")
        self.crash(phase, "apply", data["file"], "--execute", data["approval"])
        (path,) = self.cli("sessions")["journals"]
        return path

    def test_crash_after_durable_intent(self):
        path = self.interrupted("intent")
        (item,) = self.cli("restore", path)["items"]
        self.assertEqual(item["status"], "unavailable")
        self.assertTrue(self.original.exists() and self.copy.exists())

    def test_crash_after_move_before_outcome(self):
        path = self.interrupted("renamed")
        (item,) = self.cli("restore", path, "--execute", "RESTORE")["items"]
        self.assertEqual((item["phase"], item["status"]), ("intent", "restored"))
        self.assertFalse(self.original.samefile(self.copy))

    def test_crash_after_commit_then_during_restore(self):
        path = self.interrupted("done")
        self.crash("renamed", "restore", path, "--execute", "RESTORE")
        self.assertEqual(self.cli("restore", path)["items"][0]["status"], "unavailable")
        self.assertEqual(self.copy.read_bytes(), self.original.read_bytes())
        self.assertFalse(self.copy.samefile(self.original))

    def test_crash_with_staged_hardlink_target(self):
        path = self.interrupted("renamed", "hardlink")
        (item,) = self.cli("restore", path, "--execute", "RESTORE")["items"]
        self.assertEqual(item["status"], "restored")
        self.assertFalse(self.copy.samefile(self.original))

    def test_crash_after_verified_hardlink_preserves_backup(self):
        path = self.interrupted("linked", "hardlink")
        self.assertTrue(self.original.samefile(self.copy))
        (item,) = self.cli("restore", path)["items"]
        self.assertEqual(item["status"], "collision")
        alt = self.root / "rescued"
        self.cli("restore", path, "--id", item["id"], "--to", alt, "--execute", "RESTORE")
        self.assertEqual(alt.read_bytes(), b"duplicate")
        self.assertFalse(alt.samefile(self.original))

    def test_crash_during_migration_can_restore_the_source(self):
        dest = self.root / "new"
        self.crash("renamed", "migrate", self.files, dest, "--execute", "MIGRATE")
        (path,) = self.cli("sessions")["journals"]
        self.cli("restore", path, "--execute", "RESTORE")
        self.assertEqual(self.original.read_bytes(), (dest / "a").read_bytes())

    def test_permanent_delete_crashes_before_and_after_discard(self):
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        with (
            patch.object(drive, "_command", return_value=(sys.executable, "-B", "-I", str(fixture))),
            patch.dict(os.environ, DEDUP_DRIVE_FIXTURE="match"),
        ):
            for phase, status in (("renamed", "restored"), ("discarded", "unavailable")):
                with self.subTest(phase=phase):
                    target = self.write(phase, b"test")
                    data = self.preview(
                        "--strategy", "free-local", "--drive", "archive:", name=phase + ".json"
                    )
                    previous = set(self.cli("sessions")["journals"])
                    self.crash(phase, "apply", data["file"], "--execute", data["approval"])
                    (path,) = set(self.cli("sessions")["journals"]) - previous
                    self.assertFalse(target.exists())
                    (item,) = self.cli("restore", path, "--execute", "RESTORE")["items"]
                    self.assertEqual((item["phase"], item["status"]), ("intent", status))
                    if phase == "renamed":
                        self.assertEqual(target.read_bytes(), b"test")
                        target.write_bytes(b"restored")
                    else:
                        self.assertFalse(target.exists())


class ConcurrentChanges(Sandbox):
    def setUp(self):
        super().setUp()
        self.keep = self.write("keep")
        self.other = self.write("other")

    @unittest.skipUnless(os.name == "nt", "Windows sharing restrictions")
    def test_survivor_hashed_once_and_locked_across_batch(self):
        for i in range(10):
            self.write(str(i))
        data = self.preview("--protect", self.keep)
        move = filesystem.rename
        attempts = []

        def observe(source, target):
            with self.assertRaises(OSError):
                self.keep.write_bytes(b"attempt")
            attempts.append(source)
            move(source, target)

        with (
            patch.object(execute, "hashes", wraps=execute.hashes) as reader,
            patch.object(filesystem, "rename", side_effect=observe),
        ):
            self.assertEqual(self.commit_plan(data)["completed"], 11)
        self.assertEqual(len(attempts), 11)
        self.assertEqual(reader.call_count, 12)
        self.keep.write_bytes(b"unlocked")

    def test_late_hardlink_after_intent_blocks_move(self):
        data = self.preview("--protect", self.keep)
        write = journal.Journal._write

        def change(log, row):
            write(log, row)
            if row["phase"] == "intent":
                (self.root / "extra").hardlink_to(self.other)

        with patch.object(journal.Journal, "_write", change):
            self.commit_plan(data, error=True)
        self.assertTrue(self.other.exists())

    def test_new_survivor_alias_during_second_intent_stops_batch(self):
        self.write("third")
        data = self.preview("--protect", self.keep)
        first, second = (Path(r["target"]["path"]) for r in data["plan"]["actions"])
        write = journal.Journal._write
        alias = self.root / "new name"

        def change(log, row):
            write(log, row)
            if row["phase"] == "intent" and not first.exists():
                alias.hardlink_to(self.keep)

        with patch.object(journal.Journal, "_write", change):
            error = self.commit_plan(data, error=True)
        self.assertIn("Hardlink names changed", error)
        self.assertTrue(alias.samefile(self.keep))
        self.assertEqual(second.read_bytes(), b"duplicate")
        (path,) = self.cli("sessions")["journals"]
        self.cli("restore", path, "--execute", "RESTORE")
        self.assertEqual(first.read_bytes(), b"duplicate")

    def test_unverified_later_target_changed_by_another_process(self):
        self.write("additional")
        data = self.preview("--protect", self.keep)
        first, second = (Path(r["target"]["path"]) for r in data["plan"]["actions"])
        move = filesystem.rename

        def change(source, target):
            move(source, target)
            subprocess.run(
                [
                    sys.executable,
                    "-B",
                    "-c",
                    "import pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(b'DIFFERENT')",
                    second,
                ],
                cwd=ROOT,
                timeout=30,
                check=True,
            )

        with patch.object(filesystem, "rename", side_effect=change):
            self.commit_plan(data, error=True)
        self.assertFalse(first.exists())
        self.assertEqual(second.read_bytes(), b"DIFFERENT")
        (path,) = self.cli("sessions")["journals"]
        self.cli("restore", path, "--execute", "RESTORE")
        self.assertEqual(first.read_bytes(), b"duplicate")

    def test_migration_rolls_back_after_destination_changes_during_staging(self):
        dest = self.root / "new"
        move = filesystem.rename

        def change(source, target):
            move(source, target)
            if source == self.files:
                (dest / "keep").write_bytes(b"DIFFERENT")

        with patch.object(filesystem, "rename", side_effect=change):
            self.cli("migrate", self.files, dest, "--execute", "MIGRATE", error=True)
        self.assertEqual(self.keep.read_bytes(), b"duplicate")
        self.assertEqual((dest / "keep").read_bytes(), b"DIFFERENT")

    def test_migration_rollback_never_moves_a_substituted_staging_tree(self):
        displaced = self.root / "displaced"
        move = filesystem.rename

        def change(source, target):
            move(source, target)
            if source == self.files:
                move(target, displaced)
                target.mkdir()
                (target / "unrelated").write_bytes(b"another writer")

        with patch.object(filesystem, "rename", side_effect=change):
            self.cli("migrate", self.files, self.root / "new", "--execute", "MIGRATE", error=True)
        self.assertFalse(self.files.exists())
        self.assertEqual((displaced / "keep").read_bytes(), b"duplicate")
        (path,) = self.cli("sessions")["journals"]
        (item,) = self.cli("restore", path)["items"]
        self.assertEqual(item["status"], "rejected")
        self.assertEqual((Path(item["staged"]) / "unrelated").read_bytes(), b"another writer")

    def test_truncated_active_journal_stops_before_next_move(self):
        self.write("third")
        data = self.preview("--protect", self.keep)
        first, second = (Path(r["target"]["path"]) for r in data["plan"]["actions"])
        write = journal.Journal._write

        def change(log, row):
            write(log, row)
            if row["phase"] == "done":
                log.path.write_bytes(b"")

        with patch.object(journal.Journal, "_write", change):
            self.commit_plan(data, error=True)
        self.assertFalse(first.exists())
        self.assertTrue(second.exists())
