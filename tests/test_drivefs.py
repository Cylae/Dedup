"""Exercise DriveFS discovery without a live configuration or desktop client."""

import os
import tempfile
import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

from dedup import drivefs

ROOT = Path(__file__).resolve().parents[1]
POLICY = ("machine", r"SOFTWARE\Policies\Google\DriveFS")
USER = ("user", r"SOFTWARE\Google\DriveFS")
MACHINE = ("machine", r"SOFTWARE\Google\DriveFS")


class DriveFS(unittest.TestCase):
    def setUp(self):
        lab = ROOT / ".work"
        lab.mkdir(exist_ok=True)
        sandbox = tempfile.TemporaryDirectory(dir=lab)
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.values = {}
        self.registry = Mock(
            HKEY_LOCAL_MACHINE="machine",
            HKEY_CURRENT_USER="user",
            REG_SZ=1,
            REG_EXPAND_SZ=2,
            KEY_READ=1,
            KEY_WOW64_64KEY=2,
        )
        self.registry.OpenKey.side_effect = lambda hive, key, *_: nullcontext((hive, key))
        self.registry.QueryValueEx.side_effect = self._read
        self.registry.ExpandEnvironmentStrings.side_effect = lambda s: s.replace("%LAB%", str(self.root))
        self.enterContext(patch.object(drivefs, "winreg", self.registry))
        self.enterContext(patch.dict(os.environ, {"LOCALAPPDATA": str(self.root)}))

    def _read(self, location, key):
        self.assertEqual(key, "ContentCachePath")
        if location not in self.values:
            raise FileNotFoundError()
        return self.values[location]

    @staticmethod
    def _account(base: Path, account: str = "123") -> Path:
        cache = base / account / "content_cache"
        cache.mkdir(parents=True)
        return cache

    def test_registry_precedence_and_environment_expansion(self):
        policy = self._account(self.root / "policy")
        user = self._account(self.root / "user")
        machine = self._account(self.root / "machine")
        default = self._account(self.root / "Google" / "DriveFS")
        self.values = {
            POLICY: ("%LAB%/policy", 2),
            USER: (str(user.parents[1]), 1),
            MACHINE: (str(machine.parents[1]), 1),
        }
        for key, expected in ((POLICY, policy), (USER, user), (MACHINE, machine)):
            self.assertEqual(drivefs.discover(), [expected])
            del self.values[key]
        self.assertEqual(drivefs.discover(), [default])

    def test_invalid_precedence_value_cannot_select_another_root(self):
        self.values[USER] = (str(self.root), 1)
        self._account(self.root)
        for invalid in ("", "  ", "relative", 17, "%UNKNOWN%/folder", str(self.root / "%UNKNOWN%")):
            self.values[POLICY] = (invalid, 1)
            with self.subTest(value=invalid), self.assertRaises(ValueError):
                drivefs.discover()
        self.registry.QueryValueEx.side_effect = PermissionError("Denied")
        with self.assertRaises(PermissionError):
            drivefs.discover()

    def test_only_immediate_account_caches_are_selected(self):
        first = self._account(self.root, "001")
        last = self._account(self.root, "002")
        self._account(self.root / "other" / "nested")
        (self.root / "preferences.db").touch()
        (self.root / "content_cache").mkdir()
        self.values[USER] = (str(self.root), 1)
        self.assertEqual(drivefs.discover(), [first, last])
        self.assertEqual(drivefs.caches(self.root), [first, last])
        self.assertEqual(drivefs.caches(first), [first])
        self.assertEqual(drivefs.caches(self.root / "absent"), [])

    def test_discovered_root_is_never_promoted_to_a_cache(self):
        named_like_cache = self.root / "content_cache"
        child = self._account(named_like_cache)
        self.values[POLICY] = (str(named_like_cache), 1)
        self.assertEqual(drivefs.discover(), [child])

    def test_unsafe_candidate_stops_discovery(self):
        cache = self._account(self.root, "visible")
        blocked = self._account(self.root, "blocked")
        self.assertTrue(cache.exists())
        self.values[USER] = (str(self.root), 1)
        with patch.dict(os.environ, {"OneDrive": str(blocked)}), self.assertRaises(ValueError):
            drivefs.discover()

    def test_activity_detection_fails_closed(self):
        with patch.object(drivefs, "process_names") as processes:
            processes.return_value = ["desktop.exe", "MockGoogleDriveFS.exe"]
            drivefs.ensure_stopped()
            processes.return_value = ["desktop.exe", "GOOGLEDriveFS.exe"]
            with self.assertRaises(ValueError):
                drivefs.ensure_stopped()
            processes.return_value = []
            with self.assertRaises(OSError):
                drivefs.ensure_stopped()
            processes.side_effect = PermissionError("Snapshot unavailable")
            with self.assertRaises(PermissionError):
                drivefs.ensure_stopped()
