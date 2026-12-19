"""Exercise storage reporting without accessing physical device telemetry."""

import subprocess
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from dedup import audit

HERE = Path(__file__).resolve()
USAGE = SimpleNamespace(total=2**42, used=0, free=2**42)


def response(data, code=0):
    return subprocess.CompletedProcess([], code, stdout=data)


class VolumeReports(unittest.TestCase):
    def setUp(self):
        self.usage = self.enterContext(patch.object(audit.shutil, "disk_usage", return_value=USAGE))
        self.run = self.enterContext(patch.object(subprocess, "run", side_effect=AssertionError))

    def test_reports_once_for_multiple_roots_on_a_volume(self):
        report = audit.audit([str(HERE), str(HERE.parent), str(HERE)])
        self.assertIsNone(report["smart"])
        self.assertIsNone(report["hardware"])
        self.run.assert_not_called()
        self.usage.assert_called_once_with(HERE.parent)
        (volume,) = report["volumes"]
        self.assertEqual(volume["paths"], [str(HERE), str(HERE.parent)])
        self.assertEqual(volume["free_bytes"], 2**42)
        text = audit.to_text(report)
        self.assertIn("4,398,046,511,104 bytes", text)
        self.assertIn("4,096.00 GiB", text)
        self.assertIn("0 bytes", text)

    def test_blank_explicit_path_fails_before_launching_probes(self):
        with self.assertRaises(ValueError):
            audit.audit([""], hardware=True, smart=True)
        self.run.assert_not_called()

    def test_optional_failures_preserve_space_readings(self):
        with (
            patch.object(audit, "_hardware", side_effect=PermissionError("denied")),
            patch.object(audit, "_smartctl", side_effect=OSError("unavailable")),
        ):
            report = audit.audit([], hardware=True, smart=True)
        self.assertEqual(len(report["warnings"]), 2)
        self.assertIn("denied", audit.to_text(report))
        self.assertIn("unavailable", audit.to_text(report))
        self.assertEqual(report["volumes"][0]["total_bytes"], 2**42)


class Diagnostics(unittest.TestCase):
    def setUp(self):
        self.run = self.enterContext(patch.object(subprocess, "run"))
        self.enterContext(patch.object(audit, "_smartctl", return_value=HERE.parent / "fake-smartctl"))
        self.enterContext(patch.object(audit.shutil, "disk_usage", return_value=USAGE))

    def test_cim_can_return_a_partial_report(self):
        self.run.return_value = response(
            b'{"disks":[{"Size":8675309}],"physical":[],"partitions":[],'
            b'"reliability":[],"warnings":["Missing counters"]}'
        )
        system = SimpleNamespace(name="nt", environ={"SystemRoot": str(HERE.parent)})
        warnings = []
        with patch.object(audit, "os", system), patch.object(audit, "checked", return_value=HERE):
            result = audit._hardware(warnings)
        self.assertEqual(result["disks"], [{"Size": 8675309}])
        self.assertEqual(warnings, ["Missing counters"])
        self.assertIn("-NoProfile", self.run.call_args.args[0])
        self.assertIn("-NonInteractive", self.run.call_args.args[0])
        self.assertEqual(self.run.call_args.kwargs["timeout"], 30)

    def test_smart_ata_and_nvme_keep_zero_readings_and_nonzero_status(self):
        self.run.side_effect = [
            response(b'{"devices":[{"name":"/dev/sda","type":"ata"},{"name":"/dev/nvme0"}]}'),
            response(
                b'{"serial_number":"omitted","ata_smart_attributes":{"table":['
                b'{"id":5,"raw":{"value":14}},{"id":197,"raw":{"value":0}},'
                b'{"id":198,"raw":{"value":3}}]},"smart_status":{"passed":false}}',
                8,
            ),
            response(
                b'{"nvme_smart_health_information_log":{"temperature":31,'
                b'"percentage_used":0,"media_errors":123456789123456789}}'
            ),
        ]
        report = audit.audit([str(HERE)], smart=True)
        ata, nvme = report["smart"]["devices"]
        self.assertNotIn("omitted", str(report))
        self.assertEqual(
            (ata["ata_reallocated"], ata["ata_pending"], ata["ata_offline_uncorrectable"]), (14, 0, 3)
        )
        self.assertFalse(ata["passed"])
        self.assertIn("status 8", report["warnings"][0])
        self.assertEqual(nvme["nvme_media_errors"], 123456789123456789)
        self.assertEqual(nvme["temperature_c"], 31)
        self.assertEqual(nvme["nvme_percentage_used"], 0)
        self.assertIn("SMART devices (2)", audit.to_text(report))
        self.assertIn("ata_pending=0", audit.to_text(report))
        for call in self.run.call_args_list[1:]:
            args = call.args[0]
            self.assertEqual(args[1:5], ["--all", "--json", "--nocheck", "standby"])
            self.assertLessEqual(call.kwargs["timeout"], 30)
            self.assertFalse(call.kwargs.get("shell", False))

    def test_incomplete_device_name_cannot_be_an_option(self):
        self.run.return_value = response(
            b'{"devices":[{"name":"--help"},{"name":"/dev/../secret"},'
            b'{"name":"/dev/sda","type":"--test"},null]}'
        )
        report = audit.audit([str(HERE)], smart=True)
        self.run.assert_called_once()
        self.assertEqual(report["smart"]["devices"], [])
        self.assertEqual(len(report["warnings"]), 4)

    def test_one_timeout_does_not_hide_other_devices(self):
        self.run.side_effect = [
            response(b'{"devices":[{"name":"/dev/sda"},{"name":"/dev/sdb"}]}'),
            subprocess.TimeoutExpired("fake-smartctl", 30),
            response(b'{"temperature":{"current":32}}'),
        ]
        report = audit.audit([str(HERE)], smart=True)
        self.assertIn("timed out", report["warnings"][0])
        self.assertEqual(report["smart"]["devices"][0]["temperature_c"], 32)

    def test_deadline_stops_before_the_next_device(self):
        self.run.return_value = response(b'{"devices":[{"name":"/dev/sda"}]}')
        with patch.object(audit, "time", SimpleNamespace(monotonic=iter((0, 91)).__next__)):
            report = audit.audit([str(HERE)], smart=True)
        self.run.assert_called_once()
        self.assertIn("deadline", report["warnings"][0])

    def test_bad_diagnostic_data_keeps_the_volume_report(self):
        for value in (b"\xff", b"[]", b'{"devices":"x"}', b'{"devices":[],"devices":[]}'):
            with self.subTest(value=value):
                self.run.return_value = response(value)
                report = audit.audit([str(HERE)], smart=True)
                self.assertIsNone(report["smart"])
                self.assertTrue(report["volumes"])
                self.assertTrue(report["warnings"])
