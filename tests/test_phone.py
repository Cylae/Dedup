"""Use disposable Windows profile folders, including two views of the same phone."""

import gc
import io
import os
import sys
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from dedup import phone
from dedup.__main__ import main
from tests.support import ROOT, Sandbox


class PhoneReview(Sandbox):
    def setUp(self):
        super().setUp()
        profile = self.root / "profile"
        self.enterContext(patch.dict(os.environ, USERPROFILE=str(profile), HOME=str(profile)))
        self.devices = profile / "CrossDevice"
        self.storage = self.devices / "Pixel" / "storage"
        self.storage.mkdir(parents=True)

    def test_list_separates_multiple_views_without_reading_files(self):
        (self.devices / "Pixel (1)" / "storage").mkdir(parents=True)
        (self.devices / "unrelated").mkdir()
        result = self.cli("phones")
        self.assertEqual([p["name"] for p in result["phones"]], ["Pixel", "Pixel (1)"])
        self.assertEqual(result["phones"][0]["root"], str(self.storage))
        self.assertFalse(self.state.exists())

    def test_normal_plans_and_report_writes_stay_out_of_phone_storage(self):
        (self.storage / "photo.jpg").write_bytes(b"duplicate")
        self.write("local.jpg")
        self.cli("plan", self.storage, "--min-size", 0, error=True)
        result = self.cli("plan", self.root, "--min-size", 0)
        self.assertEqual(result["plan"]["actions"], [])
        report = self.storage / "new.html"
        self.cli("scan", self.files, "--report", report, error=True)
        self.assertFalse(report.exists())

    def test_phone_review_counts_storage_and_matches_the_pc_without_a_plan(self):
        (self.storage / "DCIM").mkdir()
        (self.storage / "DCIM" / "photo.jpg").write_bytes(b"duplicate")
        (self.storage / "clip.mp4").write_bytes(b"longer video")
        (self.devices / "Pixel (1)" / "storage").mkdir(parents=True)
        (self.devices / "Pixel (1)" / "storage" / "other").write_bytes(b"duplicate")
        self.write("pc.jpg")
        data = self.cli("one-click", self.files, "--phone", "Pixel", "--no-open")
        self.assertNotIn("plan", data)
        self.assertNotIn("comparison", data)
        phone = data["phone"]
        self.assertEqual((phone["mode"], phone["files"], phone["bytes"]), ("link", 2, 21))
        self.assertEqual(phone["largest"][0], {"path": "clip.mp4", "bytes": 12})
        self.assertEqual(phone["categories"][0], {"type": "video", "files": 1, "bytes": 12})
        (group,) = data["groups"]
        self.assertEqual([e["source"] for e in group["entries"]], ["local", "phone"])
        html, csv = map(Path, data["reports"])
        self.assertIn("clip.mp4", html.read_text(encoding="utf-8"))
        self.assertIn("phone", csv.read_text(encoding="utf-8"))
        self.assertEqual({p.name for p in html.parent.iterdir()}, {"matches.csv", "report.html"})
        self.assertFalse((self.state / "sessions").exists())

    def test_bluetooth_transfer_folder_only_includes_selected_types(self):
        source = self.write("Bluetooth/incoming.jpg")
        self.write("Bluetooth/second.jpg")
        self.write("Bluetooth/not-an-image.txt")
        result = self.cli("scan", "--phone-import", source.parent, "--type", "image", "--min-size", 0)
        self.assertEqual(result["phone"]["mode"], "import")
        self.assertEqual(result["phone"]["files"], 2)
        self.assertEqual(result["groups"][0]["kind"], "phone")
        self.assertFalse(self.state.exists())
        self.cli("one-click", "--phone-import", source, "--no-open", error=True)
        self.cli(
            "scan",
            "--phone-import",
            source.parent,
            "--report",
            source.parent / "report.html",
            error=True,
        )
        self.assertEqual(
            sorted(p.name for p in source.parent.iterdir()),
            ["incoming.jpg", "not-an-image.txt", "second.jpg"],
        )

    def test_phone_picker_never_adds_the_current_directory_or_opens_a_plan(self):
        (self.storage / "music.mp3").write_bytes(b"duplicate")
        for mode, name in (("phone", "Pixel"), ("phone-import", None)):
            with (
                self.subTest(mode=mode),
                patch("dedup.filesystem.local_drives", return_value=([], [])),
                patch("dedup.picker.choose_scope", return_value=(mode, name, "all", "local", False)),
                patch("dedup.__main__._choose_folder", return_value=str(self.files)),
                patch("dedup.picker.choose_strategy", side_effect=AssertionError("Unexpected plan")),
            ):
                data = self.cli("one-click", "--choose", "--no-open")
                target = self.storage if name else self.files
                self.assertEqual(data["scope"], {"roots": [str(target)], "drive": None})
                self.assertEqual(data["phone"]["mode"], "link" if name else "import")
                self.assertNotIn("plan", data)

    def test_phone_exclusion_omits_private_folder_from_inventory_and_matching(self):
        private = self.storage / "Private"
        private.mkdir()
        (private / "other.jpg").write_bytes(b"duplicate")
        (self.storage / "image.jpg").write_bytes(b"duplicate")
        result = self.cli("one-click", "--phone", "Pixel", "--exclude", private, "--no-open")
        self.assertEqual(result["phone"]["files"], 1)
        self.assertFalse(result["groups"])

    def test_launcher_compares_the_selected_phone_with_a_folder(self):
        try:
            import tkinter as tk
        except ImportError:
            self.skipTest("Tk is optional")
        try:
            window = tk.Tk()
        except tk.TclError:
            self.skipTest("Tk unavailable")
        window.withdraw()
        self.addCleanup(gc.collect)
        (self.devices / "Pixel (1)" / "storage").mkdir(parents=True)
        (self.storage / "music.mp3").write_bytes(b"duplicate")
        self.write("pc.mp3")
        errors = []

        def choose():
            try:
                (panel,) = window.winfo_children()
                widgets = panel.winfo_children()
                buttons = {
                    w["text"]: w for w in widgets if w.winfo_class() in ("TButton", "TRadiobutton")
                }
                start = buttons["Choose folder…"]
                buttons["One folder + Phone Link · report only"].invoke()
                self.assertTrue(start.instate(["disabled"]))
                combo = next(w for w in widgets if w.winfo_class() == "TCombobox")
                combo.current(0)
                combo.event_generate("<<ComboboxSelected>>")
                self.assertEqual(combo.get(), "Pixel")
                start.invoke()
            except Exception as exc:
                errors.append(exc)
            finally:
                window.quit()

        window.after(0, choose)
        with (
            patch.object(tk, "Tk", return_value=window),
            patch.object(window, "deiconify"),
            patch("dedup.filesystem.local_drives", return_value=([], [])),
            patch("dedup.__main__._choose_folder", return_value=str(self.files)),
        ):
            result = self.cli("one-click", "--choose", "--no-open")
        if errors:
            raise errors[0]
        self.assertEqual(result["groups"][0]["kind"], "mixed")
        self.assertNotIn("plan", result)

    def test_phones_details_discovers_views_transfers_and_host(self):
        (self.devices / "Pixel (1)" / "storage" / "DCIM" / "Camera").mkdir(parents=True)
        (self.devices / "Pixel (1)" / "storage" / "DCIM" / "Camera" / "shot.jpg").write_bytes(b"123456")
        pl_dir = Path(os.environ["USERPROFILE"]) / "Downloads" / "Phone Link"
        pl_dir.mkdir(parents=True)
        (pl_dir / "note.txt").write_bytes(b"hello")
        bt_dir = self.root / "bt-exchange"
        bt_dir.mkdir()
        (bt_dir / "clip.mp4").write_bytes(b"video-bytes")
        with (
            patch("dedup.phone._bluetooth_exchange_folder", return_value=bt_dir),
            patch(
                "dedup.phone.host_status",
                return_value={"phone_link": True, "cross_device": False},
            ),
        ):
            data = self.cli("phones", "--details")
        by_name = {item["name"]: item for item in data["phones"]}
        self.assertEqual(by_name["Pixel"]["files"], 0)
        self.assertIsNone(by_name["Pixel"]["latest_mtime_utc"])
        self.assertEqual(by_name["Pixel (1)"]["files"], 1)
        self.assertEqual(by_name["Pixel (1)"]["bytes"], 6)
        self.assertIsNotNone(by_name["Pixel (1)"]["latest_mtime_utc"])
        self.assertEqual(data["host"], {"phone_link": True, "cross_device": False})
        transfers = {item["kind"]: item for item in data["transfers"]}
        self.assertEqual(transfers["phone-link"]["files"], 1)
        self.assertEqual(transfers["bluetooth"]["files"], 1)
        self.assertEqual(transfers["bluetooth"]["bytes"], 11)
        # Verify text output renders host, views and transfer folders cleanly.
        out, err = io.StringIO(), io.StringIO()
        with (
            patch("dedup.phone._bluetooth_exchange_folder", return_value=bt_dir),
            patch("dedup.phone.host_status", return_value={"phone_link": True, "cross_device": True}),
            redirect_stdout(out),
            redirect_stderr(err),
        ):
            status = main(["phones", "--details", "--state", str(self.state)])
        self.assertEqual(status, 0, err.getvalue())
        self.assertIn("Phone Link host: running", out.getvalue())
        self.assertIn("bt-exchange", out.getvalue())

    def test_phone_folders_coverage_hardlinks_and_pinned_batch(self):
        camera = self.storage / "DCIM" / "Camera"
        wa = self.storage / "Android" / "media" / "com.whatsapp"
        camera.mkdir(parents=True)
        wa.mkdir(parents=True)
        # 4+ files in one CrossDevice folder exercises scan_parents pinning with phone_read=True.
        first = camera / "a.jpg"
        first.write_bytes(b"backed-up-content")
        (camera / "b.jpg").write_bytes(b"phone-only-one")
        (camera / "c.jpg").write_bytes(b"phone-only-two")
        (camera / "d.jpg").write_bytes(b"phone-only-three")
        dup = camera / "e.jpg"
        dup.hardlink_to(first)
        (wa / "voice.ogg").write_bytes(b"phone-only-one")
        (self.storage / "root.txt").write_bytes(b"root-file")
        # Matching local copy under a different name marks both hardlinked phone names backed up.
        self.write("pc-backup.jpg", b"backed-up-content")

        data = self.cli("one-click", self.files, "--phone", "Pixel", "--no-open")
        inv = data["phone"]
        folders = {row["path"]: row for row in inv["folders"]}
        self.assertIn("DCIM/Camera", folders)
        self.assertIn("Android/media/com.whatsapp", folders)
        self.assertIn("(root)", folders)
        cov = inv["coverage"]
        self.assertTrue(cov["compared"])
        self.assertEqual(cov["backed_up_files"], 2)
        self.assertEqual(cov["backed_up_bytes"], 2 * len(b"backed-up-content"))
        self.assertEqual(cov["unbacked_files"], inv["files"] - cov["backed_up_files"])
        self.assertEqual(cov["unbacked_bytes"], inv["bytes"] - cov["backed_up_bytes"])
        self.assertEqual(cov["internal_duplicate_files"], 1)
        self.assertEqual(cov["internal_duplicate_bytes"], len(b"phone-only-one"))
        html = Path(data["reports"][0]).read_text(encoding="utf-8")
        self.assertIn("DCIM/Camera", html)
        self.assertIn("phone-coverage", html)
        self.assertIn("phone-backed-filter", html)

    def test_phone_customize_omits_cache_strategy_and_review(self):
        (self.storage / "clip.mp4").write_bytes(b"video-data")
        prompts = []

        def fake_ask(prompt):
            prompts.append(prompt)
            return ""

        out, err = io.StringIO(), io.StringIO()
        with (
            patch("dedup.__main__._ask", side_effect=fake_ask),
            redirect_stdout(out),
            redirect_stderr(err),
        ):
            status = main(
                [
                    "one-click",
                    "--phone",
                    "Pixel",
                    "--customize",
                    "--no-open",
                    "--json",
                    "--state",
                    str(self.state),
                ]
            )
        self.assertEqual(status, 0, err.getvalue())
        menu = err.getvalue()
        self.assertNotIn("Refresh hash cache", menu)
        self.assertNotIn("Plan strategy", menu)
        self.assertNotIn("Review each group", menu)
        self.assertEqual(len(prompts), 1)

    def test_phone_coverage_with_drive_fixture(self):
        fixture = ROOT / "tests" / "fixtures" / "fake_rclone.py"
        with patch.dict(
            os.environ,
            DEDUP_DRIVE_FIXTURE="mixed-hashes",
        ):
            (self.storage / "cloud.txt").write_bytes(b"test")
            (self.storage / "md5-only.txt").write_bytes(b"notes")
            (self.storage / "only.txt").write_bytes(b"only-on-phone")
            with patch(
                "dedup.drive._command",
                return_value=(sys.executable, "-B", str(fixture)),
            ):
                data = self.cli("scan", "--phone", "Pixel", "--drive", "archive:", "--min-size", 0)
        self.assertTrue(data["sha256_only"])
        self.assertTrue(data["phone"]["coverage"]["compared"])
        self.assertEqual(data["phone"]["coverage"]["backed_up_files"], 1)
        self.assertEqual(data["phone"]["coverage"]["unbacked_files"], 2)

    def test_phone_backup_deduplicates_is_idempotent_and_preserves_mtime(self):
        cam = self.storage / "DCIM" / "Camera"
        cam.mkdir(parents=True)
        unique = cam / "new-photo.jpg"
        unique.write_bytes(b"brand-new-photo")
        os.utime(unique, ns=(1_700_000_000_000_000_000, 1_700_000_000_000_000_000))
        dup_a = cam / "dup-a.jpg"
        dup_b = cam / "dup-b.jpg"
        dup_a.write_bytes(b"same-bytes-on-phone")
        dup_b.write_bytes(b"same-bytes-on-phone")
        already = cam / "already.jpg"
        already.write_bytes(b"already-on-pc")
        # Simulate Windows read-only attribute seen on CrossDevice views.
        os.chmod(unique, 0o444)
        self.addCleanup(lambda: os.chmod(unique, 0o666) if unique.exists() else None)

        dest = self.root / "PhoneBackup"
        dest.mkdir()
        (dest / "Archive").mkdir()
        # Stored under a different subfolder and filename in destination.
        (dest / "Archive" / "renamed.jpg").write_bytes(b"already-on-pc")

        preview = self.cli("phone-backup", "--phone", "Pixel", dest)
        self.assertTrue(preview["dry_run"])
        self.assertEqual(preview["copy_files"], 2)
        self.assertEqual(preview["already_backed_up_files"], 1)
        self.assertEqual(preview["duplicate_on_phone_files"], 1)
        self.assertIsNone(preview["journal"])
        self.assertFalse((dest / "DCIM").exists())
        self.assertFalse((self.state / "sessions").exists())

        done = self.cli("phone-backup", "--phone", "Pixel", dest, "--execute", "BACKUP")
        self.assertFalse(done["dry_run"])
        self.assertEqual(done["copy_files"], 2)
        self.assertIsNotNone(done["journal"])
        copied = dest / "DCIM" / "Camera" / "new-photo.jpg"
        self.assertEqual(copied.read_bytes(), b"brand-new-photo")
        self.assertEqual(copied.stat().st_mtime_ns, 1_700_000_000_000_000_000)
        # Copied file must be writable even when CrossDevice source is read-only.
        self.assertTrue(os.access(copied, os.W_OK))
        self.assertTrue((dest / "DCIM" / "Camera" / "dup-a.jpg").exists())
        self.assertFalse((dest / "DCIM" / "Camera" / "dup-b.jpg").exists())

        sessions = self.cli("sessions", "--details")
        detail = sessions["details"][0]
        self.assertEqual(detail["completed"], 2)
        self.assertEqual(detail["uncertain"], 0)
        self.assertEqual(detail["recovery_candidates"], 0)
        self.assertEqual(detail["actions"], {"backup": 2})

        # Second run is strictly idempotent: copies zero files and opens no journal.
        again = self.cli("phone-backup", "--phone", "Pixel", dest, "--execute", "BACKUP")
        self.assertEqual(again["copy_files"], 0)
        self.assertEqual(again["already_backed_up_files"], 4)
        self.assertIsNone(again["journal"])

    def test_phone_backup_rejects_collisions_overlap_and_crossdevice_dest(self):
        incoming = self.write("BT/photo.jpg", b"from-phone")
        self.write("BT/other.jpg", b"another-file")
        dest = self.root / "Backup"
        dest.mkdir()
        (dest / "photo.jpg").write_bytes(b"different-content")

        err = self.cli(
            "phone-backup", "--phone-import", incoming.parent, dest, "--execute", "BACKUP", error=True
        )
        self.assertIn("already exists with different content", err)
        self.assertFalse((dest / "other.jpg").exists())
        self.assertFalse((self.state / "sessions").exists())

        # Overlapping or CrossDevice destination must be rejected.
        self.cli("phone-backup", "--phone-import", incoming.parent, incoming.parent / "sub", error=True)
        self.cli("phone-backup", "--phone", "Pixel", self.storage / "copy", error=True)

        # Case-colliding filenames simulated via normcase returning identical key.
        clean_dest = self.root / "CleanBackup"
        clean_dest.mkdir()
        with patch.object(
            os.path, "normcase", side_effect=lambda p: "same-key" if p.endswith(".jpg") else p
        ):
            err = self.cli(
                "phone-backup",
                "--phone-import",
                incoming.parent,
                clean_dest,
                "--execute",
                "BACKUP",
                error=True,
            )
        self.assertIn("Case-colliding", err)
        self.assertFalse(list(clean_dest.iterdir()))

    def test_phone_backup_deduplicates_hardlinked_import_sources(self):
        first = self.write("BT/one.jpg", b"unique-hardlinked")
        second = first.parent / "two.jpg"
        second.hardlink_to(first)
        dest = self.root / "HardlinkBackup"
        done = self.cli("phone-backup", "--phone-import", first.parent, dest, "--execute", "BACKUP")
        self.assertEqual(done["copy_files"], 1)
        self.assertEqual(done["duplicate_on_phone_files"], 1)
        self.assertEqual(sorted(p.name for p in dest.iterdir()), ["one.jpg"])
        # Keep phone.backup import referenced cleanly and confirm state separation.
        self.cli("phone-backup", "--phone-import", first.parent, self.state / "inside", error=True)
        with self.assertRaises(ValueError):
            phone.Storage.select("missing-device")
