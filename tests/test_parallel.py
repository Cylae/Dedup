"""Make overlap observable without depending on machine speed or a second disk."""

import threading
from pathlib import Path
from unittest.mock import patch

from dedup import drive, plan, scan
from dedup.model import Entry
from dedup.storage import Policy
from tests.support import Sandbox


class ParallelScan(Sandbox):
    def test_walk_drive_and_reads_overlap_without_changing_results(self):
        roots = [self.write(f"{v}/sample.MP4").parent for v in ("A", "B")]
        for root in roots:
            (root / "skip.txt").write_bytes(b"duplicate")
        client = drive.Drive()
        original_walk = scan.Scanner._walk
        original_read = scan._read
        inventories = threading.Barrier(3, timeout=5)
        reads = threading.Barrier(2, timeout=5)

        def volume(path):
            return "A:" if Path(path).is_relative_to(roots[0]) else "B:"

        def walk(scanner, paths, stop):
            inventories.wait()
            yield from original_walk(scanner, paths, stop)

        def remote(name):
            inventories.wait()
            return []

        def read(*args):
            reads.wait()
            return original_read(*args)

        expected = scan.Scanner(self.state, Policy(0), jobs=1, file_type="video").run(roots)
        with (
            patch.object(scan, "disk", side_effect=volume),
            patch.object(scan.Scanner, "_walk", walk),
            patch.object(scan, "_read", side_effect=read),
            patch.object(client, "inventory", side_effect=remote),
        ):
            result = scan.Scanner(self.state, Policy(0), file_type="video").run(
                roots, client=client, remote="archive:"
            )
        self.assertEqual(result, expected)
        self.assertEqual(result.stats["indexed"], 2)
        self.assertEqual(len(result.groups), 1)

    def test_media_limits_are_independent_inside_one_batch(self):
        batch = [Entry(disk + f"/{i}", 4096, 0, str(i)) for disk in ("C:", "D:") for i in range(20)]
        scanner = scan.Scanner(self.state, Policy())
        with (
            patch.object(scan, "disk", side_effect=lambda path: path[:2]),
            patch.object(scan.media, "concurrency", side_effect={"C:": 4, "D:": 1}.__getitem__),
        ):
            lanes = scanner._lanes(batch)
        self.assertEqual([len(lane) for lane in lanes], [5, 20, 5, 5, 5])
        self.assertTrue(all(len({e.path[0] for e in lane}) == 1 for lane in lanes))

    def test_local_failure_interrupts_remote_and_never_publishes(self):
        client = drive.Drive()
        started = threading.Event()

        def wait(remote):
            started.set()
            if not client._cancelled.wait(5):
                raise AssertionError("Remote worker was not cancelled")
            return []

        def fail(*args):
            self.assertTrue(started.wait(5))
            raise OSError("storage unavailable")

        with (
            patch.object(client, "inventory", side_effect=wait),
            patch.object(scan.Scanner, "_walk", side_effect=fail),
            self.assertRaisesRegex(OSError, "storage unavailable"),
        ):
            scan.Scanner(self.state, Policy(), cache=True).run(
                [self.files], client=client, remote="archive:"
            )
        self.assertFalse(self.state.exists())
        self.assertFalse(client._cancelled.is_set())

    def test_failure_in_one_volume_closes_other_producers(self):
        def walk(scanner, roots, stop):
            if roots[0] == "A:":
                raise ValueError("failed volume")
            for i in range(20000):
                if stop.is_set():
                    return
                yield i, str(i)

        scanner = scan.Scanner(self.state, Policy())
        with (
            patch.object(scan, "disk", side_effect=lambda path: path[:2]),
            patch.object(scan.Scanner, "_walk", walk),
            self.assertRaisesRegex(ValueError, "failed volume"),
        ):
            scanner.run(["A:", "B:"])
        self.assertFalse(any(t.name.startswith("Inventory") for t in threading.enumerate()))

    def test_one_profile_per_copy_matches_independent_previews(self):
        for i in range(12):
            self.write(str(i))
        groups = scan.Scanner(self.state, Policy(0)).run([self.files]).groups
        with patch.object(plan.fs, "link_profile", wraps=plan.fs.link_profile) as profile:
            result = plan.compare(groups)
        self.assertEqual(profile.call_count, 12)
        for row in result:
            actions = plan.actions(groups, row["strategy"])
            self.assertEqual(len(actions), row["actions"])
            self.assertEqual(row["bytes"], sum(a.target.size for a in actions))
            for kind in ["quarantine", "trash", "hardlink"]:
                self.assertEqual(row[kind], sum(a.action == kind for a in actions))

    def test_many_errors_still_show_every_affected_volume(self):
        def walk(scanner, roots, stop):
            for i in range(110):
                scanner._skip(roots[0] + str(i), OSError("read failed"))
            return iter(())

        with (
            patch.object(scan, "disk", side_effect=lambda path: path[:2]),
            patch.object(scan.Scanner, "_walk", walk),
        ):
            result = scan.Scanner(self.state, Policy(0)).run(["A:", "B:"])
        self.assertEqual(result.stats["skipped"], 220)
        self.assertEqual(len(result.warnings), 100)
        self.assertIn("A: 110, B: 110", result.warnings[0])

    def test_many_hardlinks_are_collapsed_across_metadata_windows(self):
        owner = self.write("000")
        (self.files / "zzz").hardlink_to(owner)
        for i in range(515):
            self.write(f"x{i}", i.to_bytes(9, "little"))
        self.write("other")
        result = scan.Scanner(self.state, Policy(0)).run([self.files])
        self.assertEqual(result.stats["peers"], 1)
        self.assertEqual(result.stats["indexed"], 517)
        self.assertEqual(len(result.groups), 1)
        self.assertEqual(len(result.groups[0].entries), 2)
