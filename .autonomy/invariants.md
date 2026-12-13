# Dedup verification contracts

| Contract | Executable assertion |
| --- | --- |
| Operational state changes require explicit live authorization. WhatIf leaves the preview free of report and state writes. | Pester suites Core.Native, Actions, Scan, and AuditAndReview check tokens, WhatIf, and paths. |
| A matching size or sampled hash alone cannot authorize a duplicate removal. Live evidence must match the survivor and target. | Pester Scan near-match and Actions drift cases, plus native file leases. |
| An unsafe path, out-of-scope peer, or collision cannot cause an overwrite. | Pester Core.Native, Actions, Scan, and AuditAndReview cover reparse points, protected peers, concurrent paths, and no-overwrite recovery. |
| A committed or interrupted journal entry can authorize recovery only when recorded layout and evidence agree. | Pester Core.Native WAL parsing and Actions interrupted restore and migration cases. |
| Drive scans use metadata. Trash uses the validated Drive backend and bounded process execution. | Pester Scan asserts actual fixture process arguments, checksum drift, and timeouts. |
| The standalone build is byte-identical across two builds from the same commit and runs from an isolated directory. | The gate's portable build check compares SHA-256 and runs the generated script. |
| PowerShell parses cleanly and source encoding stays ASCII without a BOM. | The gate invokes `scripts/Test-Repository.ps1 -StaticOnly`. |

Performance evidence records elapsed verification time. Hardware SMART, live Google Drive, and physical cross-volume behavior depend on host services and are outside the fixture suite.
