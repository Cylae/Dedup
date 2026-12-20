"""Real filesystem contracts, including NTFS behavior on Windows."""

import ctypes
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from dedup import filesystem as fs

ROOT = Path(__file__).resolve().parents[1]
WINDOWS = os.name == "nt"


class FileSystem(unittest.TestCase):
    def setUp(self):
        lab = ROOT / ".work"
        lab.mkdir(exist_ok=True)
        sandbox = tempfile.TemporaryDirectory(dir=lab)
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.a = self.root / "alpha"
        self.b = self.root / "beta"
        self.stage = self.root / "staged"
        self.a.write_bytes(b"plain")
        self.b.write_bytes(b"plain")

    def test_rejects_ambiguous_paths(self):
        values = ["", "   ", None, "one\0two", "//server/share", r"\\server\share"]
        if WINDOWS:
            values += [
                r"C:implicit",
                r"\\?\C:\anything",
                r"\\.\C:",
                r"\relative",
                "NUL.txt",
                "COM¹.log",
                "bad.",
                "file ",
                "file:stream",
                "CONOUT$",
                "one*two",
            ]
        for value in values:
            with self.subTest(value=value), self.assertRaises(ValueError):
                fs.checked(value, missing=True)

    def test_absent_output_must_have_a_directory_parent(self):
        child = self.stage / "new"
        self.assertEqual(child, fs.checked(child, missing=True))
        with self.assertRaises(FileNotFoundError):
            fs.checked(child)
        with self.assertRaises(NotADirectoryError):
            fs.checked(self.a / "new", missing=True)

    def test_server_placeholder_masks(self):
        for value in [0x400, 0x1000, 0x40000, 0x400000]:
            self.assertTrue(fs.unsafe(SimpleNamespace(st_mode=stat.S_IFREG, st_file_attributes=value)))
        for i in range(16):
            tag = 0x9000001A | i << 12
            self.assertTrue(fs.unsafe(SimpleNamespace(st_mode=stat.S_IFDIR, st_reparse_tag=tag)))
        self.assertFalse(fs.unsafe(self.a.stat()))
        self.assertTrue(fs.unsafe(SimpleNamespace(st_mode=stat.S_IFLNK)))
        self.assertTrue(fs.unsafe(SimpleNamespace(st_mode=stat.S_IFIFO)))

    def test_cloud_root_prefix_requires_a_segment_boundary(self):
        sync = self.root / "Synced"
        sync.mkdir()
        with patch.dict(os.environ, {"OneDrive": str(sync)}):
            with self.assertRaises(ValueError):
                fs.checked(sync / "new", missing=True)
            allowed = self.root / "Synced locally"
            self.assertEqual(allowed, fs.checked(allowed, missing=True))

    @unittest.skipUnless(WINDOWS, "Windows volume discovery")
    def test_local_drives_skip_cloud_network_unavailable_and_duplicate_letters(self):
        letters = [letter + ":\\" for letter in "CDEFGH"]
        devices = {"C:": "disk1", "D:": "disk2", "H:": "disk1"}
        with (
            patch.object(os, "listdrives", return_value=letters[::-1]),
            patch.object(fs, "_cloud_prefixes", return_value=("g:\\",)),
            patch.object(
                fs.win32, "volume", side_effect=["NTFS", "exFAT", OSError(), ValueError(), "NTFS"]
            ),
            patch.object(fs.win32, "device", side_effect=lambda root: devices[root.drive]),
        ):
            roots, skipped = fs.local_drives()
        self.assertEqual(roots, letters[:2])
        self.assertEqual([line[:3] for line in skipped], letters[2:])

    def test_unsafe_parent_blocks_even_missing_children(self):
        original = self.root / "original"
        original.mkdir()
        link = self.root / "alias"
        if WINDOWS:
            import _winapi

            _winapi.CreateJunction(str(original), str(link))
            self.addCleanup(link.rmdir)
        else:
            link.symlink_to(original, target_is_directory=True)
        with self.assertRaises(ValueError):
            fs.checked(link / "new", missing=True)
        with self.assertRaises(ValueError):
            fs.rename(self.a, link / "new")
        self.assertTrue(self.a.exists())
        self.assertFalse((original / "new").exists())

    def test_identity_and_link_graph(self):
        os.link(self.a, self.stage)
        self.assertEqual(fs.identity(self.a), fs.identity(self.stage))
        self.assertNotEqual(fs.identity(self.b), fs.identity(self.a))
        self.assertNotEqual(fs.identity(self.root), fs.identity(self.a))
        self.assertFalse(fs.linkable(self.a, self.stage))
        self.assertFalse(fs.linkable(self.b, self.a))
        self.assertEqual(set(fs.peers(self.a)), {self.a, self.stage} if WINDOWS else {self.a})

    def test_rename_refuses_replacement_for_files_and_directories(self):
        self.b.write_bytes(b"untouched")
        with self.assertRaises(FileExistsError):
            fs.rename(self.a, self.b)
        self.assertEqual(b"untouched", self.b.read_bytes())
        folder = self.root / "folder"
        folder.mkdir()
        self.stage.mkdir()
        with self.assertRaises(FileExistsError):
            fs.rename(folder, self.stage)
        destination = self.root / "published"
        original = fs.identity(folder)
        fs.rename(folder, destination)
        self.assertEqual(fs.identity(destination), original)

    def test_move_under_lease_and_rollback(self):
        before = fs.identity(self.a)
        with fs.lease(self.a, movable=True) as stream:
            self.assertEqual(stream.read(), b"plain")
            fs.rename(self.a, self.stage)
            self.assertEqual(fs.identity(self.stage), before)
            stream.seek(0)
            self.assertEqual(stream.read(), b"plain")
            with self.assertRaises(FileExistsError):
                fs.rename(self.stage, self.b)
            fs.rename(self.stage, self.a)
        self.assertEqual(fs.identity(self.a), before)

    def test_lease_allows_verified_link_swap(self):
        with fs.lease(self.a), fs.lease(self.b, movable=True):
            self.assertTrue(fs.linkable(self.a, self.b))
            fs.rename(self.b, self.stage)
            os.link(self.a, self.b)
            self.assertEqual(fs.identity(self.a), fs.identity(self.b))
            self.assertTrue(fs.linkable(self.a, self.stage))
            fs.discard(self.stage)
        self.assertFalse(self.stage.exists())
        self.assertEqual(self.b.read_bytes(), b"plain")

    def test_discard_requires_staging_and_active_lease(self):
        with self.assertRaises(ValueError):
            fs.discard(self.a)
        with fs.lease(self.a, movable=True):
            with self.assertRaises(ValueError):
                fs.discard(self.a)
            fs.rename(self.a, self.stage)
            with self.assertRaises(ValueError):
                fs.discard(self.b)
        with self.assertRaises(ValueError):
            fs.discard(self.stage)
        self.assertTrue(self.stage.exists())

    def test_change_time_detects_preserved_size_and_mtime(self):
        initial = self.a.stat()
        change = fs.change_ns(self.a)
        self.assertGreater(change, 0)
        time.sleep(0.02)
        self.a.write_bytes(b"other")
        os.utime(self.a, ns=(initial.st_atime_ns, initial.st_mtime_ns))
        self.assertEqual(initial.st_mtime_ns, self.a.stat().st_mtime_ns)
        self.assertNotEqual(change, fs.change_ns(self.a))

    def test_writer_lock_blocks_a_second_process_then_releases(self):
        code = """
import sys
from pathlib import Path
from dedup.filesystem import writer_lock
try:
    with writer_lock(Path(sys.argv[1])):
        pass
except OSError:
    sys.exit(17)
"""
        command = [sys.executable, "-B", "-c", code, str(self.root)]
        with fs.writer_lock(self.root):
            denied = subprocess.run(command, cwd=ROOT, timeout=15)
        self.assertEqual(denied.returncode, 17)
        subprocess.run(command, cwd=ROOT, check=True, timeout=15)

    def test_hardlinked_writer_lock_must_not_be_used(self):
        os.link(self.a, self.root / "writer.lock")
        with self.assertRaises(ValueError), fs.writer_lock(self.root):
            self.fail("A hardlinked lock file was accepted")
        self.assertEqual(b"plain", self.a.read_bytes())

    @unittest.skipUnless(WINDOWS, "Windows directory and file sharing")
    def test_lease_denies_external_edits_and_parent_renames(self):
        for movable in (False, True):
            with self.subTest(movable=movable), fs.lease(self.a, movable=movable):
                with self.assertRaises(OSError):
                    self.a.write_bytes(b"bad")
                with self.assertRaises(OSError):
                    self.a.rename(self.stage)
                with self.assertRaises(OSError):
                    self.root.rename(self.root.with_suffix(".moved"))
        self.assertEqual(b"plain", self.a.read_bytes())

    @unittest.skipUnless(WINDOWS, "Windows placeholders")
    def test_offline_flag_blocks_path_and_linking(self):
        change = ctypes.windll.kernel32.SetFileAttributesW
        original = self.b.stat().st_file_attributes
        self.assertTrue(change(str(self.b), original | stat.FILE_ATTRIBUTE_OFFLINE))
        self.addCleanup(change, str(self.b), original)
        self.assertTrue(fs.unsafe(self.b.lstat()))
        with self.assertRaises(ValueError):
            fs.checked(self.b, missing=True)
        self.assertFalse(fs.linkable(self.a, self.b))

    @unittest.skipUnless(WINDOWS, "NTFS streams")
    def test_named_stream_blocks_both_link_directions(self):
        self.assertTrue(fs.plain(self.a))
        Path(str(self.a) + ":note").write_bytes(b"other content")
        self.assertFalse(fs.plain(self.a))
        self.assertFalse(fs.linkable(self.a, self.b))
        self.assertFalse(fs.linkable(self.b, self.a))

    def test_named_directory_stream_blocks_migration(self):
        self.assertFalse(fs.plain_directory(self.a))
        self.assertTrue(fs.plain_directory(self.root))
        if WINDOWS:
            Path(str(self.root) + ":note").write_bytes(b"directory metadata")
        elif hasattr(os, "setxattr"):
            os.setxattr(self.root, "user.note", b"directory metadata")
        else:
            self.skipTest("This platform does not expose directory streams.")
        self.assertFalse(fs.plain_directory(self.root))

    @unittest.skipUnless(WINDOWS, "NTFS inheritance")
    def test_changed_access_rules_block_hardlinking(self):
        # Preserve all entries but protect the DACL from further inheritance.
        from dedup import win32

        self.assertTrue(fs.linkable(self.a, self.b))
        descriptor = win32.security(self.a)
        acl = ctypes.c_void_p()
        present, defaulted = ctypes.c_uint32(), ctypes.c_uint32()
        security = ctypes.windll.advapi32
        self.assertTrue(
            security.GetSecurityDescriptorDacl(
                descriptor,
                ctypes.byref(present),
                ctypes.byref(acl),
                ctypes.byref(defaulted),
            )
        )
        self.assertTrue(present.value and acl.value)
        self.assertEqual(
            0,
            security.SetNamedSecurityInfoW(
                str(self.a),
                1,
                0x80000004,
                None,
                None,
                acl,
                None,
            ),
        )
        self.assertFalse(fs.linkable(self.a, self.b))

    @unittest.skipUnless(WINDOWS, "Windows aliases")
    def test_short_names_are_canonicalized_before_cloud_exclusion(self):
        folder = self.root / "Folder with a long name"
        folder.mkdir()
        buffer = ctypes.create_unicode_buffer(32768)
        self.assertTrue(ctypes.windll.kernel32.GetShortPathNameW(str(folder), buffer, len(buffer)))
        alias = Path(buffer.value)
        self.assertEqual(folder, fs.checked(alias))
        with patch.dict(os.environ, {"OneDrive": str(folder)}), self.assertRaises(ValueError):
            fs.checked(alias / "unseen", missing=True)

    @unittest.skipUnless(WINDOWS, "NTFS long names")
    def test_long_path_enumeration(self):
        parent = self.root
        while len(str(parent)) < 280:
            parent /= "segment_" * 4
        parent.mkdir(parents=True)
        linked = parent / "long"
        os.link(self.a, linked)
        self.assertEqual({linked, self.a}, set(fs.peers(linked)))
        with fs.lease(linked) as stream:
            self.assertEqual(b"plain", stream.read())
