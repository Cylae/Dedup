# Storage audit

Run a space check for a local file or directory from the project folder.

```powershell
python -m dedup audit .
python -m dedup audit . --report space.txt
```

The default check measures the whole volume containing each path. It does
not walk the directory tree. Multiple paths on the same drive and device
share one row. The JSON output records the time in UTC, the platform,
device numbers and raw total, used and free bytes. Windows also reports
the filesystem type. Text reports add GiB for readability.

## Optional device information

The following command also requests machine-wide hardware information.
It can inspect disks outside the path list and wake sleeping devices.

```powershell
python -m dedup audit . --hardware --smart --report audit.json
```

- `--hardware` runs a fixed, noninteractive Windows PowerShell query for
  disk models, sector sizes, partitions, physical media and reliability
  counters. Individual [CIM queries](https://learn.microsoft.com/en-us/powershell/module/cimcmdlets/get-ciminstance)
  may fail because of permissions or missing providers. The query process
  has a 30-second limit.
- `--smart` uses an optional [smartctl](https://www.smartmontools.org/)
  installation in the standard Windows location or on a trusted local
  `PATH`. It discovers devices and reads SMART attributes. It requests
  a standby check, starts no self-tests and makes no settings changes.
  Discovery and each device query get up to 30 seconds within a shared
  90-second budget.

Neither probe requests elevation. Local volume readings remain available
when an optional tool is missing, a driver declines access or a timeout
occurs. Hardware access was simulated in the automated tests.

## Read the results

Check `warnings` first. A missing value or `null` means no reading was
available. A reported zero remains zero. Some controllers expose only a
subset of counters. A nonzero [smartctl exit status](https://manpages.debian.org/bookworm/smartmontools/smartctl.8.en.html#EXIT_STATUS)
can carry diagnostic flags alongside usable readings, so the device report
keeps both.

The SMART section includes a device name, optional model, firmware,
temperature, power-on hours and the reported health check. For NVMe, look
for percentage used, media errors and the critical warning field. For ATA,
the report extracts raw attributes 5, 197 and 198 when available. Consult
the device vendor for attribute interpretation. Audit results never trigger
cleanup. Keep reports private because they may reveal paths, connected
devices and hardware details.
