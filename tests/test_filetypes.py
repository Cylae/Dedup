"""The selection used by the picker, CLI, local walk, Drive and plan rebuild must agree."""

import io
from contextlib import redirect_stderr
from unittest.mock import patch

from dedup import filetypes
from dedup.__main__ import parser
from dedup.drive import Drive
from dedup.model import Entry
from dedup.scan import Scanner
from dedup.storage import Policy
from tests.support import Sandbox


class FileTypes(Sandbox):
    def test_classification_and_validation(self):
        examples = {
            "video": "x.Mp4",
            "text": "readme.TXT",
            "image": "a.HeIc",
            "audio": "x.FLAC",
            "document": "a.pdf",
            "presentation": "a.pptx",
            "spreadsheet": "a.xlsx",
            "ebook": "x.epub",
            "archive": "one.tar.gz",
            "app": "foo.msi",
            "system": "a.dll",
            "code": "a.py",
            "config": "a.ini",
            "data": "b.sqlite",
            "design": "c.stl",
            "font": "foo.ttf",
            "subtitle": "show.srt",
            "mail": "a.eml",
            "web": "index.html",
            "disk": "boot.iso",
            "backup": "copy.bak",
            "none": ".hidden",
            "other": "a.zzzz",
        }
        self.assertEqual(set(examples), set(filetypes.LABELS) - {"all"})
        for kind, name in examples.items():
            self.assertEqual(filetypes.classify(name), kind)
        self.assertEqual(filetypes.selection("text,VIDEO,video"), "video,text")
        for invalid in ("", "all,text", "z", "video,"):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parser().parse_args(["scan", ".", "--type", invalid])

    def test_filter_applies_before_hash_including_explicit_paths(self):
        self.write("folder.txt/clip.Mp4")
        self.write("folder.txt/copy.mkv")
        self.write("a.txt")
        ignored = self.write("b.pdf")
        self.write("c.avi")
        result = self.cli(
            "scan", self.files, ignored, "--min-size", 0, "--type", "video", "--exclude-ext", "avi"
        )
        self.assertEqual(result["stats"]["indexed"], 2)
        self.assertEqual(result["stats"]["hashed"], 2)
        self.assertEqual(result["stats"]["groups"], 1)
        with patch("builtins.input", side_effect=["13", "text,video", ""]):
            result = self.cli("scan", self.files, "--min-size", 0, "--customize")
        self.assertEqual(result["stats"]["indexed"], 4)

    def test_mixed_scope_and_rebuild_retain_selection(self):
        self.write("a.MOV")
        self.write("b.mkv")
        self.write("c.txt")
        self.write("d.pdf")
        preview = self.preview("--type", "video,text")
        self.assertEqual(preview["plan"]["file_type"], "video,text")
        self.assertEqual(len(preview["plan"]["actions"]), 2)
        self.write("new.mp3")
        self.assertEqual(self.cli("apply", preview["file"])["approval"], preview["approval"])
        self.write("another.mp4")
        self.assertIn("changed", self.cli("apply", preview["file"], error=True))

    def test_remote_filter_and_exact_rejected_count(self):
        client = Drive()
        entries = [
            Entry("archive:" + name, 5, 0, name, "drive", sha256="a" * 64)
            for name in ("a.mp4", "b.MKV", "c.txt", "d.avi")
        ]
        client.warnings = ["Skipped 7 ambiguous records"]
        client.skipped = 7
        with patch.object(client, "inventory", return_value=entries):
            result = Scanner(self.state, Policy(0, exclude_ext=(".avi",)), file_type="video").run(
                [], client=client, remote="archive:"
            )
        self.assertEqual(result.stats["drive"], 2)
        self.assertEqual(result.stats["skipped"], 7)
        self.assertEqual(len(result.groups), 1)

    def test_nonmatching_hardlink_name_never_becomes_a_target(self):
        a = self.write("a.mkv")
        (self.files / "alias.txt").hardlink_to(a)
        keep = self.write("keep.mp4")
        preview = self.preview("--type", "video", "--protect", keep, "--allow-peers")
        self.assertEqual(preview["plan"]["actions"], [])
