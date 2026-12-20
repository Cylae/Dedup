"""Read volume usage and optional machine-wide device diagnostics."""

import os
import re
import shutil
import subprocess
import sys
import time
from datetime import UTC, datetime
from pathlib import Path

from .filesystem import checked
from .storage import parse

# Keep the command static. Paths supplied by the caller never enter PowerShell.
_CIM = r"""
$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$PSHOME\Modules"
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$issues = [Collections.Generic.List[string]]::new()
function Read-StorageClass($namespace, $class, $fields) {
    try {
        Get-CimInstance -Namespace $namespace -ClassName $class -OperationTimeoutSec 5 |
            Select-Object -Property $fields
    } catch {
        $issues.Add("Cannot query $class ($($_.Exception.Message))")
    }
}
$storage = 'root/Microsoft/Windows/Storage'
$report = [ordered]@{
    disks = @(Read-StorageClass 'root/cimv2' 'Win32_DiskDrive' @(
        'Index', 'Model', 'InterfaceType', 'Size', 'BytesPerSector', 'Partitions', 'Status'
    ))
    physical = @(Read-StorageClass $storage 'MSFT_PhysicalDisk' @(
        'DeviceId', 'FriendlyName', 'BusType', 'MediaType', 'HealthStatus', 'Size',
        'LogicalSectorSize', 'PhysicalSectorSize', 'SpindleSpeed'
    ))
    partitions = @(Read-StorageClass $storage 'MSFT_Partition' @(
        'DiskNumber', 'PartitionNumber', 'DriveLetter', 'Offset', 'Size', 'IsBoot', 'IsSystem'
    ))
    reliability = @(Read-StorageClass $storage 'MSFT_StorageReliabilityCounter' @(
        'DeviceId', 'Temperature', 'TemperatureMax', 'Wear', 'PowerOnHours',
        'ReadErrorsTotal', 'ReadErrorsUncorrected', 'WriteErrorsTotal', 'WriteErrorsUncorrected'
    ))
    warnings = $issues.ToArray()
}
ConvertTo-Json -InputObject $report -Depth 5 -Compress
"""


def _probe(program: Path, *args: str, timeout: float = 30) -> tuple[int, dict]:
    try:
        result = subprocess.run(
            [str(program), *args],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise TimeoutError(f"{program.name} timed out.") from exc
    try:
        data = parse(result.stdout)
    except ValueError as exc:
        raise ValueError(f"Invalid {program.name} response (exit {result.returncode}).") from exc
    if not isinstance(data, dict):
        raise ValueError(f"Expected an object from {program.name}.")
    return result.returncode, data


def _hardware(warnings: list[str]) -> dict:
    if os.name != "nt" or "SystemRoot" not in os.environ:
        raise OSError("Windows CIM is unavailable.")
    program = checked(Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe")
    code, report = _probe(program, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", _CIM)
    if code:
        raise OSError(f"The Windows hardware query exited with status {code}.")
    for key in ("disks", "physical", "partitions", "reliability"):
        items = report.get(key)
        if not isinstance(items, list) or not all(isinstance(item, dict) for item in items):
            raise ValueError(f"Invalid CIM collection {key}.")
    issues = report.pop("warnings", [])
    if not isinstance(issues, list) or not all(isinstance(item, str) for item in issues):
        raise ValueError("Invalid CIM warning list.")
    warnings.extend(issues)
    return {key: report[key] for key in ("disks", "physical", "partitions", "reliability")}


def _smartctl() -> Path:
    folders = [
        Path(os.environ[key]) / "smartmontools/bin"
        for key in ("ProgramFiles", "ProgramFiles(x86)")
        if key in os.environ
    ]
    folders.extend(Path(item.strip('"')) for item in os.get_exec_path())
    for folder in folders:
        if not folder.is_absolute():
            continue
        try:
            program = checked(folder / ("smartctl.exe" if os.name == "nt" else "smartctl"))
            if program.is_file() and os.access(program, os.X_OK):
                return program
        except (OSError, ValueError):
            continue
    raise OSError("Cannot find smartctl in a trusted local installation or on PATH.")


def _metrics(data: dict) -> dict:
    """Keep the readings, leaving out serial numbers and command-line metadata."""

    def section(key):
        value = data.get(key, {})
        if not isinstance(value, dict):
            raise ValueError(f"Invalid SMART section {key}.")
        return value

    nvme = section("nvme_smart_health_information_log")
    table = section("ata_smart_attributes").get("table", [])
    if not isinstance(table, list):
        raise ValueError("Expected a list of ATA attributes.")
    sectors = {}
    for attribute in table:
        if isinstance(attribute, dict) and isinstance(attribute.get("raw"), dict):
            if attribute.get("id") in (5, 197, 198):
                sectors[attribute["id"]] = attribute["raw"].get("value")
    return {
        "model": data.get("model_name"),
        "firmware": data.get("firmware_version"),
        "passed": section("smart_status").get("passed"),
        "temperature_c": section("temperature").get("current", nvme.get("temperature")),
        "power_on_hours": section("power_on_time").get("hours", nvme.get("power_on_hours")),
        "nvme_percentage_used": nvme.get("percentage_used"),
        "nvme_media_errors": nvme.get("media_errors"),
        "nvme_critical_warning": nvme.get("critical_warning"),
        "ata_reallocated": sectors.get(5),
        "ata_pending": sectors.get(197),
        "ata_offline_uncorrectable": sectors.get(198),
    }


def _smart(warnings: list[str]) -> dict:
    program = _smartctl()
    deadline = time.monotonic() + 90
    code, inventory = _probe(program, "--scan", "--json")
    if code:
        warnings.append(f"smartctl discovery returned status {code}.")
    devices = inventory.get("devices", [])
    if not isinstance(devices, list):
        raise ValueError("Invalid smartctl inventory.")
    readings = []
    for device in devices:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            warnings.append("Stopped SMART queries at the 90-second deadline.")
            break
        if not isinstance(device, dict):
            warnings.append("Skipped a malformed SMART device record.")
            continue
        name, kind = device.get("name"), device.get("type", "")
        if (
            not isinstance(name, str)
            or not re.fullmatch(r"/dev/[\w.,+/-]+", name)
            or ".." in name.split("/")
            or not isinstance(kind, str)
            or (kind and not re.fullmatch(r"\w[\w.,+/-]*", kind))
        ):
            warnings.append("Skipped an unexpected SMART device name or type.")
            continue
        args = ["--all", "--json", "--nocheck", "standby"]
        if kind:
            args.extend(("--device", kind))
        try:
            exit_code, data = _probe(program, *args, name, timeout=min(30, remaining))
            if exit_code:
                warnings.append(f"smartctl returned status {exit_code} for {name}.")
            readings.append(
                {
                    "device": name,
                    "type": kind,
                    "protocol": device.get("protocol"),
                    "exit_code": exit_code,
                    **_metrics(data),
                }
            )
        except (OSError, ValueError) as exc:
            warnings.append(f"SMART query for {name} failed. {exc}")
    return {"scan_exit_code": code, "devices": readings}


def audit(paths: list[str], *, hardware: bool = False, smart: bool = False) -> dict:
    """Collect capacities once per device. The optional probes never request elevation."""
    volumes: dict[tuple[str, int], dict] = {}
    for value in paths or ["."]:
        path = checked(value)
        device = path.stat().st_dev
        key = (path.drive, device)
        if key not in volumes:
            usage = shutil.disk_usage(path if path.is_dir() else path.parent)
            filesystem = None
            if os.name == "nt":
                from .win32 import volume

                filesystem = volume(path)
            volumes[key] = {
                "paths": [],
                "device": device,
                "filesystem": filesystem,
                "total_bytes": usage.total,
                "free_bytes": usage.free,
                "used_bytes": usage.used,
            }
        if str(path) not in volumes[key]["paths"]:
            volumes[key]["paths"].append(str(path))
    report: dict = {
        "format": "dedup-audit-1",
        "captured_utc": datetime.now(UTC).isoformat(),
        "platform": sys.platform,
        "volumes": list(volumes.values()),
        "hardware": None,
        "smart": None,
        "warnings": [],
    }
    for name, requested, probe in (("hardware", hardware, _hardware), ("smart", smart, _smart)):
        if requested:
            try:
                report[name] = probe(report["warnings"])
            except (OSError, ValueError) as exc:
                report["warnings"].append(f"Cannot collect {name} data. {exc}")
    return report


def to_text(report: dict) -> str:
    """Format a report for a human reader while preserving byte counts."""
    lines = [f"Storage audit · {report['platform']} · {report['captured_utc']}"]
    for volume in report["volumes"]:
        lines.extend(("", f"Volume {volume['device']} ({volume['filesystem'] or 'unknown filesystem'})"))
        lines.extend(f"  {path}" for path in volume["paths"])
        for key in ("total", "used", "free"):
            value = volume[f"{key}_bytes"]
            lines.append(f"  {key.title():<6} {value:,} bytes ({value / (1 << 30):,.2f} GiB)")
    sections = dict(report["hardware"] or {})
    if report["smart"] is not None:
        sections["SMART devices"] = report["smart"]["devices"]
    for name, rows in sections.items():
        lines.extend(("", f"{name[:1].upper() + name[1:]} ({len(rows)})"))
        for row in rows:
            lines.append("  " + " · ".join(f"{k}={v}" for k, v in row.items() if v is not None))
    if report["warnings"]:
        lines.extend(("", "Warnings", *("  " + message for message in report["warnings"])))
    return "\n".join(lines) + "\n"
