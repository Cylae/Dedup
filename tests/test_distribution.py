"""Verify published instructions and the installed command surface."""

import re
import subprocess
import sys
import tomllib
import unittest

from dedup import __version__
from dedup.__main__ import parser
from tests.support import ROOT


class Distribution(unittest.TestCase):
    def test_versions_and_entry_points_agree(self):
        with (ROOT / "pyproject.toml").open("rb") as stream:
            package = tomllib.load(stream)["project"]
        self.assertEqual(package["version"], __version__)
        self.assertEqual(package["scripts"]["dedup"], "dedup.__main__:main")
        self.assertEqual(package["dependencies"], [])

    def test_documentation_links_and_sections_resolve(self):
        for doc in (ROOT / "README.md", *(ROOT / "docs").glob("*.md")):
            content = doc.read_text(encoding="utf-8")
            for url in re.findall(r"\[[^\]]+\]\(([^)]+)\)", content):
                if url.startswith("https://"):
                    continue
                with self.subTest(page=doc.name, link=url):
                    name, _, anchor = url.partition("#")
                    target = doc.parent / name if name else doc
                    self.assertTrue(target.is_file())
                    if anchor:
                        headings = re.findall(r"^#+ (.+)$", target.read_text(encoding="utf-8"), re.M)
                        self.assertIn(anchor, [h.lower().replace(" ", "-") for h in headings])

    def test_every_example_names_a_real_command(self):
        help_text = parser().format_help()
        for doc in (ROOT / "README.md", *(ROOT / "docs").glob("*.md")):
            for cmd in re.findall(r"python -m dedup ([a-z-]+)", doc.read_text(encoding="utf-8")):
                self.assertIn(cmd, help_text)

    def test_documented_sample_from_an_isolated_process(self):
        result = subprocess.run(
            [sys.executable, "-B", "-I", ROOT / "examples" / "preview.py"],
            cwd=ROOT,
            timeout=30,
            check=True,
            capture_output=True,
            encoding="utf-8",
        )
        self.assertIn("1 duplicate group ", result.stdout)
        self.assertIn("copy.txt", result.stdout)
        self.assertIn("original.txt", result.stdout)
        self.assertNotIn("edited.txt", result.stdout)
