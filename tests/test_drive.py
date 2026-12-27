"""Drive behavior and the command boundary, without installing or running rclone."""

import io
import json
import os
import subprocess
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from dedup import drive
from dedup.drive import Drive, normalize, within

FOLDER = "archive:Photos"
REMOTE = '{"name":"archive","type":"drive","source":"file"}'
FILE = {
    "Path": "2019-10-01T00:00:00Z",
    "IsDir": False,
    "ID": "first",
    "Size": 20,
    "ModTime": "1970-01-01T01:00:01.234567891+01:00",
    "Hashes": {"MD5": "A" * 32, "SHA-256": "B" * 64},
}


class RemoteNames(unittest.TestCase):
    def test_normalize_preserves_literal_filenames(self):
        self.assertEqual(normalize("Album 1:/été\\abc:123/"), "Album 1:été/abc:123")
        self.assertEqual(normalize("@profile:/"), "@profile:")

    def test_reject_invalid_scope_or_connection_override(self):
        for name in (
            "",
            None,
            "x:",
            "C:/Photos",
            "--flag:",
            ":drive:",
            "drive,type=local:",
            "gdrive:../outside",
            "gdrive:foo/./bar",
            "gdrive:foo//bar",
            "a b :p",
            "drive:a\0b",
            "drive:foo\r\n",
            "drive:\x1b[1m",
            "drive:foo\\..\\file",
        ):
            with self.subTest(name=name), self.assertRaises(ValueError):
                normalize(name)

    def test_protection_matches_tree_and_profile(self):
        self.assertTrue(within("Archive:Photos/kid.jpg", "archive:\\Photos"))
        self.assertTrue(within("Archive:Photos/kid.jpg", "archive:"))
        self.assertTrue(within("Archive:Photos", "archive:Photos"))
        self.assertFalse(within("Archive:photos/kid.jpg", "archive:Photos"))
        self.assertFalse(within("Archive:Photos2/kid.jpg", "archive:Photos"))
        self.assertFalse(within("Other:Photos/kid.jpg", "archive:Photos"))

    def test_blocks_excluded_executable_directories_and_relative_path_elements(self):
        folder = Path(__file__).resolve().parent
        client = Drive(exclude=(str(folder),))
        with (
            patch.object(os, "get_exec_path", return_value=[".", "", str(folder)]),
            patch.object(drive, "checked", side_effect=AssertionError),
            self.assertRaises(OSError),
        ):
            client.inventory(FOLDER)


class Metadata(unittest.TestCase):
    def setUp(self):
        self.client = Drive()
        # No test can fall through to an rclone installation on the host.
        self.enterContext(patch.object(drive, "_command", side_effect=AssertionError))
        self.backend = self.enterContext(patch.object(self.client, "_backend"))
        self.listing = self.enterContext(patch.object(self.client, "_list"))

    def scan(self, *rows):
        self.listing.return_value = rows
        return self.client.inventory("archive:/")

    def test_timestamp_keeps_nanoseconds_and_raw_filename(self):
        (entry,) = self.scan(FILE)
        self.assertEqual(entry.mtime_ns, 1234567891)
        self.assertEqual(entry.path, "archive:2019-10-01T00:00:00Z")
        self.assertEqual((entry.source, entry.identity), ("drive", "first"))
        self.assertEqual((entry.sha256, entry.md5), ("b" * 64, "a" * 32))
        self.assertEqual(self.client.warnings, [])

    def test_single_digest_support(self):
        for hash_name, length in (("sha256", 64), ("md5", 32)):
            (entry,) = self.scan(dict(FILE, Hashes={hash_name: "a" * length}))
            self.assertEqual(getattr(entry, hash_name), "a" * length)

    def test_folder_ending_in_colon_is_not_the_remote_root(self):
        self.listing.return_value = [dict(FILE, Path="a/b.txt")]
        for root in ("archive:Photos:", "archive:Paris/2026:", "archive::"):
            with self.subTest(root=root):
                (entry,) = self.client.inventory(root + "/")
                self.assertEqual(entry.path, root + "/a/b.txt")
                self.assertTrue(within(entry.path, root))

    def test_large_listing_counts_ambiguous_names_and_ids_across_batches(self):
        count = 10_000
        rows = [dict(FILE, Path=f"season/{n}.txt", ID=str(n)) for n in range(count)]
        rows.extend((dict(rows[0], ID="extra", Hashes={}), dict(rows[1], Path="elsewhere", IsDir=True)))
        self.listing.return_value = iter(rows)
        accepted = self.client.inventory("archive:Photos")
        self.assertEqual(self.client.skipped, 4)
        self.assertEqual([e.identity for e in accepted], [str(n) for n in range(2, count)])

    def test_duplicate_paths_and_ids_count_even_ineligible_records(self):
        for extra in (
            dict(FILE, ID="other", Hashes={}),
            dict(FILE, Path="other"),
            dict(FILE, Path="../ignored", Size=0),
            FILE,
        ):
            with self.subTest(row=extra):
                self.assertEqual(self.scan(FILE, extra), [])
                self.assertEqual(self.client.skipped, 2)
                self.assertIn("Skipped 2", self.client.warnings[-1])

    def test_bad_metadata_never_downgrades_to_a_weaker_digest(self):
        changes = [
            dict(IsDir=True),
            dict(IsDir=0),
            dict(ID=""),
            dict(ID="a\tb"),
            dict(Size=True),
            dict(Size=-1),
            dict(Size=2**63),
            dict(OrigID="shortcut"),
            dict(Hashes={}),
            dict(Hashes={"SHA-256": "xyz", "md5": "a" * 32}),
            dict(ModTime="yesterday"),
            dict(ModTime="1970-01-01T00:00:00"),
            dict(Hashes={"sha256": None}),
            dict(Hashes={"SHA-256": "a" * 64, "sha256": "b" * 64}),
            dict(Path="file\\name"),
            dict(Path="/leading"),
            dict(Path="trailing/"),
            dict(Path="foo/../file"),
            dict(Path=None),
        ]
        for change in changes:
            with self.subTest(change=change):
                self.assertEqual(self.scan(dict(FILE, **change)), [])

    def test_protected_remote_or_non_file_never_gets_trashed(self):
        (entry,) = self.scan(FILE)
        self.listing.reset_mock()
        for change in (
            dict(source="local"),
            dict(protected=True),
            dict(path="archive:"),
            dict(path="archive:/filename"),
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.client.trash(replace(entry, **change))
        self.listing.assert_not_called()

    def test_live_drift_stops_the_request(self):
        (entry,) = self.scan(FILE)
        changes = [
            dict(Size=19),
            dict(ModTime="1970-01-01T01:00:01.234567892+01:00"),
            dict(ID="First"),
            dict(Path="other"),
            dict(IsDir=True),
            dict(Hashes={}),
            dict(Hashes={"md5": "a" * 32}),
            dict(Hashes={"sha256": "b" * 64, "md5": "d" * 32}),
        ]
        for change in changes:
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.listing.return_value = [dict(FILE, **change)]
                self.client.trash(entry)

    def test_same_name_in_file_or_ancestor_is_ambiguous(self):
        (entry,) = self.scan(FILE)
        for row in (dict(FILE, ID="other", Hashes={}), dict(FILE, IsDir=True)):
            with self.assertRaisesRegex(ValueError, "ambiguous"):
                self.listing.return_value = [FILE, row]
                self.client.trash(entry)
        self.listing.return_value = [dict(Path="Photos", IsDir=True)] * 2
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.client.trash(replace(entry, path=FOLDER + "/photo.jpg"))

    def test_unfiltered_verification_stops_on_a_hidden_same_name_sibling(self):
        (entry,) = self.scan(FILE)

        def listing(path, *options):
            # A profile with auth_owner_only enabled can hide an unowned sibling.
            if "--drive-auth-owner-only=false" in options:
                return [FILE, dict(FILE, ID="shared")]
            return [FILE]

        self.listing.side_effect = listing
        for owned in (True, False):
            with self.subTest(owned=owned), self.assertRaisesRegex(ValueError, "ambiguous"):
                self.client.verify(entry, owned=owned)

    def test_ownership_check_requires_current_metadata_and_distinct_listing(self):
        (entry,) = self.scan(FILE)
        for rows in (
            [],
            [dict(FILE, ID="other")],
            [dict(FILE, Size=True)],
            [dict(FILE, IsDir=0)],
            [dict(FILE, ModTime="invalid")],
            [dict(FILE, Hashes={})],
            [FILE, FILE],
        ):
            self.listing.side_effect = [[FILE], rows]
            with self.subTest(rows=rows), self.assertRaisesRegex(ValueError, "ownership"):
                self.client.verify(entry, owned=True)
            self.assertIn("--drive-auth-owner-only=true", self.listing.call_args.args)

    def test_owner_listing_ignores_inconsequential_display_differences(self):
        (entry,) = self.scan(FILE)
        self.listing.side_effect = [
            [FILE],
            [dict(FILE, MimeType="application/octet-stream", ModTime="1970-01-01T00:00:01.234567891Z")],
        ]
        self.client.verify(entry, owned=True)


class Transport(unittest.TestCase):
    def setUp(self):
        fixture = Path(__file__).parent / "fixtures" / "fake_rclone.py"
        self.enterContext(
            patch.object(
                drive,
                "_command",
                return_value=(
                    sys.executable,
                    "-B",
                    "-I",
                    str(fixture),
                ),
            )
        )
        self.enterContext(
            patch.dict(
                os.environ,
                DEDUP_DRIVE_FIXTURE="ok",
                RCLONE_EXCLUDE="*",
                RCLONE_LOG_FILE="dummy",
                RCLONE_OUTPUT_FILE="dummy",
            )
        )
        self.calls = self.enterContext(patch.object(subprocess, "Popen", wraps=subprocess.Popen))
        self.client = Drive(timeout=10)

    def test_requires_a_unique_direct_backend(self):
        for data in (
            "[]",
            "{}",
            "[null]",
            f"[{REMOTE},{REMOTE}]",
            "[" + REMOTE.replace("drive", "local") + "]",
            '[{"name":"archive","type":"drive","type":"local"}]',
        ):
            with (
                self.subTest(data=data),
                patch.object(self.client, "_run", return_value=io.StringIO(data)),
            ):
                with self.assertRaises(ValueError):
                    self.client.inventory(FOLDER)

    def test_picker_offers_only_valid_unique_drive_roots(self):
        rows = [
            dict(name=name, type="drive")
            for name in ("Work", "my photos", "G", "inline,key=1", "a:b", "twice", "twice", "alias")
        ]
        rows += [
            dict(name="other", type="local"),
            dict(name="ALIAS", type="local", source="environment"),
        ]
        with patch.object(self.client, "_run", return_value=io.StringIO(json.dumps(rows))):
            self.assertEqual(self.client.profiles(), ["my photos:", "Work:"])

    def test_only_one_attempt_even_after_a_failed_trash_request(self):
        (entry,) = self.client.inventory(FOLDER)
        os.environ["DEDUP_DRIVE_FIXTURE"] = "fail-trash"
        with self.assertRaisesRegex(OSError, "status 92"):
            self.client.trash(entry)
        commands = [call.args[0] for call in self.calls.call_args_list]
        self.assertEqual(sum("deletefile" in command for command in commands), 1)

    def test_no_shell_trash_is_bound_to_drive_and_a_single_path(self):
        (entry,) = self.client.inventory(FOLDER)
        self.client.trash(entry)
        commands = [call.args[0] for call in self.calls.call_args_list]
        self.assertEqual(
            [cmd[4] for cmd in commands],
            ["listremotes", "lsjson", "listremotes", "lsjson", "lsjson", "deletefile"],
        )
        self.assertIn("--recursive", commands[1])
        self.assertIn("--hash", commands[1])
        self.assertIn("--drive-skip-shortcuts=true", commands[1])
        last = commands[-1]
        self.assertEqual(last[5], "archive,type=drive,use_trash=true:Photos/O'Brien & famille.jpg")
        self.assertIn("--drive-use-trash=true", last)
        self.assertEqual(last[last.index("--retries") + 1], "1")
        self.assertEqual(last[last.index("--low-level-retries") + 1], "1")
        self.assertFalse(any(call.kwargs.get("shell") for call in self.calls.call_args_list))

    def test_tuning_only_applies_to_recursive_inventory(self):
        client = Drive(checkers=12, tps=15)
        (entry,) = client.inventory(FOLDER)
        client.verify(entry)
        for call in self.calls.call_args_list:
            command = call.args[0]
            if "--recursive" in command:
                self.assertIn("--checkers=12", command)
                self.assertIn("--tpslimit=15", command)
                self.assertIn("--drive-list-chunk=1000", command)
                self.assertIn("--drive-fast-list-bug-fix=true", command)
            else:
                self.assertIn("--tpslimit=8", command)
                self.assertNotIn("--checkers=12", command)

        for settings in (dict(tps=0), dict(tps=21), dict(checkers=17), dict(checkers=0)):
            with self.assertRaises(ValueError):
                Drive(**settings)

    def test_nonzero_exit_discards_complete_json(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "error"
        with self.assertRaisesRegex(OSError, "status 5"):
            self.client.inventory(FOLDER)

    def test_timeout_cancels_stalled_listing(self):
        os.environ["DEDUP_DRIVE_FIXTURE"] = "timeout"
        with self.assertRaisesRegex(TimeoutError, "lsjson"):
            Drive(timeout=1).inventory(FOLDER)

    def test_empty_and_broken_streams(self):
        for data in ("[]", "[\n]\n"):
            self.assertEqual(list(drive._rows(io.StringIO(data))), [])
        self.assertEqual(list(drive._rows(io.StringIO(json.dumps([FILE])))), [FILE])
        for data in (
            "",
            "[\n",
            "[\n{}\n",
            "[\n{},\n]",
            "[\n{}\n{}\n]",
            "[\n]\n{}",
            "[\nnull\n]",
            '[\n{"ID":"a","ID":"b"}\n]',
        ):
            with self.subTest(data=data), self.assertRaises(ValueError):
                list(drive._rows(io.StringIO(data)))
