"""Build from the working tree and execute the zipapp away from its sources."""

import os
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

from dedup.storage import mkdir
from scripts.build import ROOT, build


class PortableBuild(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory(dir=mkdir(ROOT / ".work"))
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        self.bundle = self.root / "dedup.pyz"

    def test_repeatable_build_with_only_runtime_files(self):
        build(self.bundle)
        first = self.bundle.read_bytes()
        build(self.bundle)
        self.assertEqual(self.bundle.read_bytes(), first)
        with zipfile.ZipFile(self.bundle) as archive:
            expected = {"__main__.py", "dedup/explorer.html"}
            expected.update("dedup/" + f.name for f in (ROOT / "dedup").glob("*.py"))
            self.assertEqual(set(archive.namelist()), expected)
            self.assertIsNone(archive.testzip())
            for item in archive.infolist():
                self.assertEqual(item.date_time, (1980, 1, 1, 0, 0, 0))

    def test_execute_isolated_zipapp_and_render_report(self):
        build(self.bundle)
        source = self.root / "test folder"
        source.mkdir()
        for file in ("original.txt", "copy.txt", "ignored.mp4"):
            (source / file).write_bytes(b"matched")
        report = self.root / "report.html"
        result = subprocess.run(
            [
                sys.executable,
                "-I",
                "-B",
                self.bundle,
                "scan",
                source,
                "--type",
                "text",
                "--min-size",
                "0",
                "--report",
                report,
            ],
            cwd=self.root,
            capture_output=True,
            timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode(errors="replace"))
        page = report.read_text(encoding="utf-8")
        for fragment in (
            "Duplicate explorer",
            "original.txt",
            "copy.txt",
            'id="file-type"',
            '"file_type":"text"',
        ):
            self.assertIn(fragment, page)
        self.assertNotIn("ignored.mp4", page)
        self.assertNotIn("@@EXTENSIONS@@", page)
        self.assertNotIn("@@TYPE_LABELS@@", page)

    def test_existing_hardlink_is_untouched(self):
        original = self.root / "original"
        original.write_bytes(b"keep")
        self.bundle.hardlink_to(original)
        with self.assertRaises(ValueError):
            build(self.bundle)
        self.assertEqual(original.read_bytes(), b"keep")
        self.assertTrue(self.bundle.samefile(original))
        self.assertEqual(set(self.root.iterdir()), {original, self.bundle})

    def test_unsafe_output_parent_is_rejected(self):
        target = self.root / "target"
        target.mkdir()
        alias = self.root / "alias"
        if os.name == "nt":
            import _winapi

            _winapi.CreateJunction(str(target), str(alias))
            self.addCleanup(alias.rmdir)
        else:
            alias.symlink_to(target, target_is_directory=True)
        with self.assertRaises(ValueError):
            build(alias / self.bundle.name)
        self.assertFalse(list(target.iterdir()))
