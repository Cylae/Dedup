"""Candidate selection, peer policy and digest grouping."""

import os
import unittest
from dataclasses import replace
from unittest.mock import patch

from dedup import filesystem as fs
from dedup.model import Entry
from dedup.plan import actions, compare, matches
from dedup.scan import WINDOW, Scanner, group_by_digest, rank, recheck_duplicates
from dedup.storage import Policy
from tests.support import Sandbox


class Inventory(Sandbox):
    def scan(self, **kwargs):
        return Scanner(self.state, Policy(min_size=0), **kwargs).run([self.files])

    def test_equal_size_and_samples_do_not_establish_a_duplicate(self):
        for name, middle in zip("abc", (b"0", b"0", b"1"), strict=True):
            self.write(name, b"L" * WINDOW + middle + b"R" * WINDOW)
        self.write("d", b"Z" * (2 * WINDOW + 1))
        self.write("unique", b"short")
        result = self.scan()
        self.assertEqual(result.stats["samples"], 4)
        self.assertEqual(result.stats["hashed"], 3)
        self.assertEqual(len(result.groups), 1)
        self.assertEqual(len(result.groups[0].entries), 2)
        self.assertEqual(result.groups[0].potential, 2 * WINDOW + 1)

    def test_explicit_empty_and_size_filters(self):
        self.write("a", b"")
        self.write("b", b"")
        self.assertFalse(self.scan().groups)
        (group,) = self.scan(include_empty=True).groups
        self.assertEqual(group.potential, 0)
        self.assertFalse(Scanner(self.state, Policy(), include_empty=True).run([self.files]).groups)

    def test_overlap_nested_roots_and_unreadable_entries(self):
        a = self.write("folder/a")
        self.write("folder/b")
        self.write("folder/.git/data")
        self.write(".dedup-quarantine/held")
        self.write("bad.dedup_bak_123")
        result = Scanner(self.state, Policy(0)).run([a, a.parent, self.files, self.files])
        self.assertEqual(result.stats["indexed"], 2)
        self.assertEqual(len(result.groups), 1)
        with patch("dedup.scan.fs.lease", side_effect=PermissionError("locked")):
            skipped = self.scan()
        self.assertEqual(skipped.stats["skipped"], 2)
        self.assertFalse(skipped.groups)

    def test_deterministic_order_across_worker_counts(self):
        for i in reversed(range(16)):
            self.write(f"sub/{i}", bytes([i % 5]))
        self.assertEqual(self.scan(jobs=1), self.scan(jobs=4))

    def test_changed_copy_leaves_no_group_at_comparison(self):
        self.write("first")
        copy = self.write("second")
        scan = self.scan()
        copy.write_bytes(b"changed")
        recheck_duplicates(scan, "local")
        self.assertEqual(scan.stats["skipped"], 1)
        self.assertEqual(scan.stats["groups"], 0)
        self.assertEqual(scan.stats["potential"], 0)
        self.assertFalse(scan.groups)

    def test_disappearance_during_comparison_does_not_stop_hardlink_checks(self):
        a = self.write("first")
        b = self.write("second")
        transient = self.write("tmp/apply_patch.bat")
        scan = self.scan()
        transient.unlink()
        transient.parent.rmdir()
        rows = {row["strategy"]: row for row in compare(scan.groups)}
        self.assertEqual(len(rows), 5)
        self.assertEqual(rows["hardlink"]["actions"], int(fs.linkable(a, b)))

    def test_existing_hardlinks_are_not_duplicates(self):
        a = self.write("alpha")
        (self.files / "other").hardlink_to(a)
        result = self.scan()
        self.assertEqual(result.stats["indexed"], 1)
        self.assertEqual(result.stats["peers"], 1)
        self.assertEqual(result.stats["hashed"], 0)

    @unittest.skipUnless(os.name == "nt", "Windows external peer discovery")
    def test_external_peer_propagates_protection_and_exclusion(self):
        a = self.write("alpha")
        b = self.write("beta")
        external = self.root / "protected.tmp"
        external.hardlink_to(a)
        data = self.cli("scan", self.files, "--min-size", 0, "--protect", external)
        first = data["groups"][0]["entries"][0]
        self.assertTrue(first["protected"])
        self.assertFalse(first["covered"])
        self.assertCountEqual(first["peers"], [str(a), str(external)])
        excluded = self.cli("scan", self.files, "--min-size", 0, "--exclude-ext", "tmp")
        self.assertFalse(excluded["groups"])
        self.assertFalse(self.preview("--protect", b, "--allow-peers")["plan"]["actions"])

    def test_state_peers_never_become_targets(self):
        a = self.write("alpha")
        self.write("beta")
        self.state.mkdir()
        (self.state / "data").hardlink_to(a)
        self.assertFalse(self.scan().groups)

    def test_cache_hit_and_change_with_preserved_time(self):
        a = self.write("alpha")
        self.write("beta")
        self.assertEqual(self.scan(cache=True).stats["hashed"], 2)
        self.assertEqual(self.scan(cache=True).stats["hits"], 2)
        info = a.stat()
        a.write_bytes(b"DIFFERENT")
        os.utime(a, ns=(info.st_atime_ns, info.st_mtime_ns))
        result = self.scan(cache=True)
        self.assertEqual(result.stats["hashed"], 1)
        self.assertFalse(result.groups)

    def test_large_paths(self):
        nested = "/".join(["long_file_tree"] * 21)
        a = self.write(nested + "/a")
        b = self.write(nested + "/b")
        self.assertGreater(len(str(a)), 260)
        result = self.commit_plan(self.preview("--protect", a))
        self.assertFalse(b.exists())
        self.cli("restore", result["journal"], "--execute", "RESTORE")
        self.assertEqual(b.read_bytes(), a.read_bytes())

    def test_unique_sizes_avoid_content_access(self):
        for i in range(1, 21):
            self.write(str(i), b"1" * i)
        with patch.object(fs, "lease", side_effect=AssertionError):
            result = self.scan()
        self.assertEqual(result.stats["hashed"], 0)


class Decisions(unittest.TestCase):
    def setUp(self):
        self.a = Entry("abc", 100, 10, "a", sha256="a" * 64, md5="1" * 32)
        self.b = replace(self.a, path="b", identity="b", mtime_ns=20)
        self.cloud = replace(
            self.a, source="drive", path="photos:f", identity="C", sha256="", mtime_ns=1
        )

    def test_order_and_protected_precedence(self):
        members = [self.a, self.b, self.cloud]
        for rule, expected in (
            ("local", self.a),
            ("drive", self.cloud),
            ("shortest", self.b),
            ("newest", self.b),
            ("oldest", self.cloud),
        ):
            with self.subTest(rule=rule):
                self.assertEqual(min(members, key=lambda e: rank(e, rule)), expected)
                chosen = replace(self.b, protected=True)
                self.assertEqual(min([*members, chosen], key=lambda e: rank(e, rule)), chosen)

    def test_no_fallback_with_conflicting_strong_evidence(self):
        conflict = replace(self.b, sha256="b" * 64)
        self.assertFalse(group_by_digest([self.a, conflict, self.cloud], "local"))
        self.assertFalse(matches(self.a, conflict))
        self.assertFalse(matches(self.a, replace(self.b, md5="f" * 32)))
        self.assertFalse(matches(self.a, replace(self.b, sha256="")))

    def test_cross_source_weak_match_does_not_duplicate_a_strong_group(self):
        (group,) = group_by_digest([self.a, self.b, self.cloud], "local")
        self.assertEqual(group.kind, "mixed")
        self.assertEqual(group.potential, 200)
        self.assertEqual(group.evidence, "md5")
        (row,) = actions([group], "trash")
        self.assertEqual(row.target, self.cloud)

    def test_directional_strategies_require_strong_pairs_even_in_mixed_groups(self):
        weak = group_by_digest([self.a, self.b, self.cloud], "local")
        for strategy in ("keep-local", "keep-drive", "drive-duplicates", "clean-drive", "free-local"):
            self.assertEqual(actions(weak, strategy), [])
        strong = replace(self.cloud, path="archive:strong", identity="strong", sha256=self.a.sha256)
        groups = group_by_digest([self.a, strong, self.cloud], "drive")
        (row,) = actions(groups, "keep-local")
        self.assertEqual((row.target, row.survivor), (strong, self.a))
        wrong = {row.group: {"keep": strong.path, "targets": [self.a.path]}}
        with self.assertRaises(ValueError):
            actions(groups, "keep-local", choices=wrong)

    def test_clean_drive_falls_back_to_one_cloud_survivor(self):
        cloud = replace(self.cloud, sha256=self.a.sha256)
        extra = replace(cloud, path="archive:extra", identity="extra")
        groups = group_by_digest([cloud, extra], "local")
        self.assertEqual(actions(groups, "clean-drive"), actions(groups, "drive-duplicates"))
        self.assertEqual(len(actions(groups, "clean-drive")), 1)
        self.assertFalse(actions(groups, "keep-local"))

    def test_match_requires_distinct_identities(self):
        self.assertFalse(matches(self.a, replace(self.a, path="alias")))
        self.assertTrue(matches(self.a, replace(self.cloud, identity="a")))

    def test_hardlink_batches_use_scanned_device_ids(self):
        entries = [replace(self.a, path=name, identity=name) for name in ("1:a", "1:b", "2:a", "2:b")]
        groups = group_by_digest(entries, "local")
        rows = actions(groups, "hardlink", eligible=lambda a, b: True)
        self.assertEqual(
            [(r.survivor.identity, r.target.identity) for r in rows],
            [("1:a", "1:b"), ("2:a", "2:b")],
        )

    def test_independent_comparison_for_drive_only_groups(self):
        cloud2 = replace(self.cloud, identity="c", path="photos:F")
        groups = group_by_digest([self.cloud, cloud2], "drive")
        rows = {r["strategy"]: r for r in compare(groups)}
        self.assertEqual(rows["trash"]["actions"], 1)
        self.assertEqual(rows["smart-trash"]["bytes"], 100)
        self.assertEqual(rows["quarantine"]["actions"], 0)
        self.assertEqual(rows["hardlink"]["actions"], 0)
