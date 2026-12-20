"""Equivalence and lifetime checks for the scan optimizations."""

import hashlib
import io
import os
import unittest
from pathlib import Path
from unittest.mock import patch

from dedup import filesystem as fs
from dedup import scan
from dedup.storage import Policy
from tests.support import Sandbox


class FastScan(Sandbox):
    def test_directory_filter_matches_policy_at_each_level(self):
        state = self.files / "sub" / "custom-state"
        policy = Policy(
            0,
            exclude=(str(self.files / "ignored"), str(self.files / "sub" / "other")),
            exclude_ext=(".txt", ".gz"),
        )
        for parent in (self.files, self.files / "sub", self.files / "deep" / "dir"):
            self.assertFalse(policy.blocked(parent, state))
            blocked = policy.child_filter(parent, state)
            for name in (
                "custom-state",
                "CUSTOM-STATE",
                "ignored",
                "other",
                ".git",
                "appDATA",
                ".dedup-tmp-abc",
                "copy.DEDUP_BAK_123",
                ".txt",
                "x.TXT",
                "a.tar.gz",
                "héllo",
                "unrelated",
                "ignored2",
                "other.txt",
            ):
                with self.subTest(parent=parent, name=name):
                    self.assertEqual(blocked(name), policy.blocked(parent / name, state))

    def test_tiny_batch_respects_manual_jobs(self):
        for i in range(32):
            self.write(str(i))
        with (
            patch.object(scan.media, "concurrency", return_value=4),
            patch.object(scan, "ThreadPoolExecutor", wraps=scan.ThreadPoolExecutor) as pool,
        ):
            auto = scan.Scanner(self.state, Policy(0)).run([self.files])
            pool.assert_not_called()
            manual = scan.Scanner(self.state, Policy(0), jobs=4).run([self.files])
            pool.assert_called_once_with(max_workers=4)
        self.assertEqual(auto, manual)
        self.assertEqual(auto.stats["hashed"], 32)

    def test_adaptive_reads_hash_to_eof_including_short_reads(self):
        class Short(io.BytesIO):
            def read(self, size=-1):
                return super().read(min(size, 701))

        for size in (
            0,
            1,
            scan.WINDOW - 1,
            scan.WINDOW,
            scan.WINDOW + 1,
            scan.WINDOW + scan.BLOCK,
            2 * scan.BLOCK + 19,
        ):
            data = bytes(range(256)) * (size // 256) + bytes(range(size % 256))
            expected = (
                hashlib.sha256(data).hexdigest(),
                hashlib.md5(data, usedforsecurity=False).hexdigest(),
            )
            for stream in (io.BytesIO(data), Short(data)):
                self.assertEqual(scan.hashes(stream), expected)


@unittest.skipUnless(os.name == "nt", "Windows handle lifetime")
class HeldDirectories(Sandbox):
    def setUp(self):
        super().setUp()
        self.names = [str(self.write(str(i))) for i in range(12)]

    def test_pinned_ancestry_blocks_rename_and_cannot_be_reused(self):
        moved = self.root / "moved"
        path = Path(self.names[0])
        with fs.scan_parents(self.names) as pin:
            self.assertIsNotNone(pin)
            with self.assertRaises(OSError):
                self.files.rename(moved)
            with self.assertRaises(ValueError):
                pin.check(self.root / "sibling")
            with (
                patch.object(fs.win32, "device", return_value="another disk"),
                self.assertRaises(ValueError),
            ):
                pin.check(path)
            with patch.object(fs.win32, "_basic") as basic:
                basic.return_value.attributes = 0x410
                with self.assertRaises(ValueError):
                    pin.check(path)
        with self.assertRaises(ValueError):
            pin.check(path)
        self.files.rename(moved)

    def test_pin_failure_and_mixed_directories_fall_back(self):
        scanner = scan.Scanner(self.state, Policy(0))
        normal = scanner.run([self.files])
        with patch.object(fs.win32, "pin", side_effect=PermissionError) as pin:
            fallback = scanner.run([self.files])
            self.assertTrue(pin.called)
        self.assertEqual(normal, fallback)
        self.assertEqual(normal.stats["hashed"], len(self.names))
        with fs.scan_parents([*self.names, str(self.root / "another")]) as mixed:
            self.assertIsNone(mixed)

    def test_held_directory_does_not_hide_file_replacement(self):
        original = scan._read
        target = Path(self.names[-1])

        def change(entry, quick, cache, pinned):
            if entry.path == str(target):
                self.assertIsNotNone(pinned)
                target.rename(self.root / "previous")
                target.write_bytes(b"CHANGED!!")
            return original(entry, quick, cache, pinned)

        with patch.object(scan, "_read", side_effect=change):
            result = scan.Scanner(self.state, Policy(0), jobs=1).run([self.files])
        self.assertEqual(result.stats["skipped"], 1)
        self.assertEqual(len(result.groups[0].entries), len(self.names) - 1)
        self.assertNotIn(str(target), {e.path for e in result.groups[0].entries})
