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
    def test_read_local_listing_and_reject_backend_for_drive(self):
        config = self.root / "rclone.conf"
        config.write_text("[testlocal]\ntype = local\n", encoding="utf-8")
        data = b"local rclone fixture"
        file = self.write("with space.txt", data)
        client = drive.Drive(timeout=15)
        with patch.dict(os.environ):
            for key in list(os.environ):
                if key.upper().startswith("RCLONE_"):
                    del os.environ[key]
            os.environ["RCLONE_CONFIG"] = str(config)
            os.environ["RCLONE_CACHE_DIR"] = str(self.root / "cache")
            with client._run(
                "lsjson", "testlocal:" + str(self.files), *drive._HASHES, *drive._OPTIONS
            ) as stream:
                rows = list(drive._rows(stream))
            self.assertEqual([row["Path"] for row in rows], [file.name])
            self.assertIn(hashlib.sha256(data).hexdigest(), rows[0]["Hashes"].values())
            with self.assertRaisesRegex(ValueError, "direct Google Drive"):
                client.inventory("testlocal:")
