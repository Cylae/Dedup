"""Large input, cache, metadata and storage scheduling regressions."""

import json
import os
import random
import sqlite3
import subprocess
import sys
import unittest
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from dedup import catalog, media
from dedup.model import Entry
from dedup.scan import Scanner
from dedup.storage import Policy
from tests.support import ROOT, Sandbox


class Scale(Sandbox):
    @unittest.skipUnless(os.name == "nt", "Windows working set measurements")
    def test_review_benchmark_verifies_both_size_distributions(self):
        run = subprocess.run(
            [sys.executable, "-B", ROOT / "scripts/benchmark.py", "--review", "--count", "100"],
            cwd=self.root,
            capture_output=True,
            timeout=30,
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        results = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertEqual([r["workload"] for r in results], ["unique", "same"])
        for result in results:
            self.assertEqual(result["records"], 100)
            self.assertEqual(result["verified_actions"], 2)
            stages = result["stages"]
            self.assertEqual(list(stages), ["scan", "plan", "export"])
            peaks = [stage["peak_mib"] for stage in stages.values()]
            self.assertGreater(peaks[0], 0)
            self.assertEqual(peaks, sorted(peaks))
            self.assertTrue(all(stage["seconds"] >= 0 for stage in stages.values()))

    def test_drive_singletons_are_pruned_after_local_size_lookup(self):
        for local in ([], [(1, "a"), (4, "b"), (4, "c")]):
            cloud = [Entry(str(i), i, 0, str(i), source="drive") for i in (1, 2, 3, 3, 5)]
            with catalog.inventory(local, self.state) as db:
                sizes = catalog.match_sizes(db, cloud)
                self.assertEqual(sizes, {1} if local else set())
                self.assertEqual([e.size for e in cloud], [1, 3, 3] if local else [3, 3])
                candidates = {row[0] for row in db.execute("SELECT size FROM candidates")}
                self.assertEqual(candidates, {1, 4} if local else set())

    def test_matching_samples_cross_batches_but_different_centers_stay_separate(self):
        edge = bytes(65536)
        for i in range(257):
            self.write(f"{i:03}", edge + (i % 256).to_bytes(2) + edge)
        with (
            patch.object(catalog, "MEMORY_LIMIT", 5),
            patch("dedup.scan.ThreadPoolExecutor", wraps=ThreadPoolExecutor) as pool,
        ):
            scan = Scanner(self.state, Policy(0), jobs=2).run([self.files])
        pool.assert_called_once_with(max_workers=2)
        self.assertEqual(scan.stats["samples"], 257)
        self.assertEqual(scan.stats["hashed"], 257)
        self.assertEqual(len(scan.groups), 1)
        self.assertEqual({Path(e.path).name for e in scan.groups[0].entries}, {"000", "256"})

    @unittest.skipUnless(os.name == "nt", "Windows drive letters")
    def test_overlapping_root_drive_casing_cannot_create_a_false_duplicate(self):
        file = self.write("only.txt")
        path = str(file.drive.lower()) + str(file)[len(file.drive) :]
        result = self.cli("scan", self.files, path, "--min-size", 0)
        self.assertEqual(result["stats"]["indexed"], 1)
        self.assertFalse(result["groups"])

    def test_late_alias_during_hash_removes_stale_evidence(self):
        from dedup import scan

        file = self.write("alpha")
        self.write("beta")
        original = scan.hashes

        def changed(stream):
            result = original(stream)
            if not (self.root / "alias").exists():
                (self.root / "alias").hardlink_to(file)
            return result

        with patch.object(scan, "hashes", side_effect=changed):
            result = Scanner(self.state, Policy(0), jobs=1).run([self.files])
        self.assertEqual(result.stats["skipped"], 1)
        self.assertFalse(result.groups)

    def test_spill_exact_boundary_and_cleanup(self):
        for count in (32768, 32769):
            with self.subTest(count=count):
                with catalog.inventory(((i, str(i)) for i in range(count)), self.state) as db:
                    file = db.execute("PRAGMA database_list").fetchone()[2]
                    self.assertEqual(bool(file), count > catalog.MEMORY_LIMIT)
                    self.assertEqual(db.execute("SELECT count(*) FROM files").fetchone()[0], count)
                    if file:
                        self.assertTrue(Path(file).is_relative_to(self.root))
                self.assertFalse(list(self.root.glob(".dedup-tmp-*")))
                self.assertFalse(self.state.exists())

    def test_keyboard_interrupt_cleans_temporary_index(self):
        with patch.object(catalog, "MEMORY_LIMIT", 0), self.assertRaises(KeyboardInterrupt):
            with catalog.inventory([(1, "test")], self.root / "new" / "nested") as db:
                self.assertTrue(db.execute("PRAGMA database_list").fetchone()[2])
                raise KeyboardInterrupt()
        self.assertEqual(list(self.root.iterdir()), [self.files])

    def test_sqlite_failure_returns_an_operational_error(self):
        with patch.object(catalog, "_open", side_effect=sqlite3.OperationalError("disk full")):
            self.assertIn("disk full", self.cli("scan", self.files, error=True))

    def test_invalid_workers(self):
        for value in (0, 5, True, None, "many"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                Scanner(self.state, Policy(), jobs=value)

    def test_reusing_scanner_resets_counts_and_warnings(self):
        a = self.write("a")
        self.write("b")
        scanner = Scanner(self.state, Policy(0))
        with patch("dedup.scan.fs.lease", side_effect=PermissionError("locked")):
            old = scanner.run([self.files])
        a.unlink()
        new = scanner.run([self.files])
        self.assertEqual(len(old.warnings), 2)
        self.assertEqual(new.warnings, [])
        self.assertEqual(new.stats["indexed"], 1)
        self.assertEqual(new.stats["skipped"], 0)

    def test_reference_matches_independent_bytes_across_batches(self):
        rng = random.Random(221)
        blocks = [rng.randbytes(48) for _ in range(169)]
        expected = defaultdict(set)
        for i in range(521):
            body = rng.choice(blocks)
            path = self.write(f"sub {i % 7}/name {i}", body)
            expected[body].add(str(path))
        wanted = {frozenset(names) for names in expected.values() if len(names) > 1}
        with patch.object(catalog, "MEMORY_LIMIT", 5):
            scan = Scanner(self.state, Policy(0), jobs=4).run([self.files, self.files / "sub 2"])
        self.assertEqual({frozenset(e.path for e in group.entries) for group in scan.groups}, wanted)
        self.assertEqual(scan.stats["hashed"], 521)
        self.assertEqual(scan.stats["skipped"], 0)
        self.assertFalse(list(self.root.glob(".dedup-tmp-*")))

    def test_unique_sizes_do_not_query_file_identity(self):
        for i in range(1, 11):
            self.write(str(i), b"a" * i)
        with patch("dedup.scan.fs.stat_identity", side_effect=AssertionError):
            result = Scanner(self.state, Policy(0)).run([self.files])
        self.assertEqual(result.stats["local"], 10)

    @unittest.skipUnless(os.name == "nt", "Windows volume handles")
    def test_media_classification_and_safe_fallback(self):
        for props, expected in [
            ((17, 0), 4),
            ((17, None), 4),
            ((11, 0), 2),
            ((11, 1), 1),
            ((17, 1), 1),
            ((0, None), 1),
        ]:
            with self.subTest(props=props), patch.object(media, "_properties", return_value=props):
                self.assertEqual(media.concurrency("C:"), expected)
        with patch.object(media, "_properties", side_effect=OSError("denied")):
            self.assertEqual(media.concurrency("C:"), 1)

    def test_volume_limits_cached_separately_per_scan(self):
        limits = {}
        with patch.object(media, "concurrency", side_effect={"C:": 4, "D:": 1}.get) as probe:
            for _ in range(2):
                self.assertEqual(media.reader_limit("C:", limits), 4)
                self.assertEqual(media.reader_limit("D:", limits), 1)
            self.assertEqual(probe.call_count, 2)
            self.assertEqual(media.reader_limit("D:", {}), 1)
            self.assertEqual(probe.call_count, 3)

    def test_explicit_jobs_do_not_require_a_probe(self):
        self.write("a")
        self.write("b")
        with patch.object(media, "concurrency", side_effect=AssertionError):
            self.cli("scan", self.files, "--min-size", 0, "--jobs", 1)
        with patch.object(media, "concurrency", return_value=2) as probe:
            self.cli("scan", self.files, "--min-size", 0, "--jobs", "auto")
            probe.assert_called_once()
