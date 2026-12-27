"""Exercise an installed rclone using only a private local backend."""

import hashlib
import os
import shutil
import unittest
from unittest.mock import patch

from dedup import drive
from tests.support import Sandbox


@unittest.skipUnless(shutil.which("rclone"), "Optional rclone executable unavailable")
class LocalBackend(Sandbox):
    def setUp(self):
        super().setUp()
        config = self.root / "rclone.conf"
        config.write_text("[testlocal]\ntype = local\n", encoding="utf-8")
        self.enterContext(patch.dict(os.environ))
        for key in list(os.environ):
            if key.upper().startswith("RCLONE_"):
                del os.environ[key]
        os.environ["RCLONE_CONFIG"] = str(config)
        os.environ["RCLONE_CACHE_DIR"] = str(self.root / "cache")
        self.client = drive.Drive(timeout=15)

    def listing(self, *args):
        with self.client._run(
            "lsjson", "testlocal:" + str(self.files), *drive._HASHES, *drive._OPTIONS, *args
        ) as stream:
            return list(drive._rows(stream))

    def test_read_local_listing_and_reject_backend_for_drive(self):
        data = b"local rclone fixture"
        file = self.write("with space.txt", data)
        rows = self.listing()
        self.assertEqual([row["Path"] for row in rows], [file.name])
        self.assertIn(hashlib.sha256(data).hexdigest(), rows[0]["Hashes"].values())
        with self.assertRaisesRegex(ValueError, "direct Google Drive"):
            self.client.inventory("testlocal:")

    def test_real_recursive_listing_with_unicode_paths_and_parallel_checksums(self):
        expected = {}
        for index in range(128):
            relative = f"été {index % 8}/東京 🐱/O'Brien & {index}.txt"
            body = bytes([index]) * index
            self.write(relative, body)
            expected[relative] = hashlib.sha256(body).hexdigest()
        rows = self.listing("--recursive", "--fast-list", "--files-only", "--checkers=4")
        self.assertEqual(len(rows), len(expected))
        self.assertEqual({r["Path"]: r["Hashes"]["sha256"] for r in rows}, expected)
        shallow = self.listing("--max-depth", "1", "--drive-auth-owner-only=false")
        self.assertEqual(len(shallow), 8)
        self.assertTrue(all(r["IsDir"] for r in shallow))
