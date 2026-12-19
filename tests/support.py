"""Run the real argument parser against an isolated project-local file tree."""

import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from dedup.__main__ import main
from dedup.storage import mkdir

ROOT = Path(__file__).resolve().parents[1]


class Sandbox(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=mkdir(ROOT / ".work"))
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.files = self.root / "private samples"
        self.files.mkdir()
        self.state = self.root / ".dedup"

    def write(self, name, data=b"duplicate"):
        path = self.files / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def cli(self, *args, error=False):
        argv = [*map(str, args), "--json", "--state", str(self.state)]
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = main(argv)
        if error:
            self.assertEqual(status, 1, (argv, out.getvalue()))
            return err.getvalue()
        self.assertEqual(status, 0, (argv, err.getvalue()))
        return json.loads(out.getvalue())

    def preview(self, *flags, name="plan.json"):
        return self.cli("plan", self.files, "--min-size", 0, "--save", self.root / name, *flags)

    def commit_plan(self, data, **kwargs):
        return self.cli("apply", data["file"], "--execute", data["approval"], **kwargs)
