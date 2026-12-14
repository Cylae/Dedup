# Architecture decisions

DedupMaster is a Windows PowerShell module with a small C# layer for Windows file handles, hashing and Shell operations. The launcher and the portable script expose the same commands. A scan supplies candidates. Only the live execution path can authorize an action on a candidate.

## Why keep two languages?

PowerShell already provides the command surface, completion, object pipelines, confirmation prompts and Windows inventory queries. C# owns operations where handle lifetime, byte comparisons, file sharing and rollback matter. Both forms of distribution compile the same C# sources in the running PowerShell process. Users can run the portable script without installing a separate .NET SDK.

A full rewrite would require proving compatibility with existing journals and reproducing NTFS behavior such as link limits, peer discovery and rollback. Future performance work should start with measurements of traversal, grouping and hash throughput on representative storage. A bounded C# implementation can replace a measured bottleneck behind the existing PowerShell contract.

## From scan to recovery

```mermaid
flowchart TD
    Local[Local inventory and hashing] --> Scan[Duplicate groups]
    Drive[Drive metadata via rclone] --> Scan
    Scan --> Auto[AutoPilot planning]
    Scan --> Explorer[Offline HTML report]
    Auto -->|Compare| Summary[Five strategy summaries]
    Scan --> Review[Interactive selection]
    Auto --> Approval[Review and authorization]
    Review --> Approval
    Approval --> Validate[Validate the complete batch]
    Validate --> Live[Check current evidence for a pair]
    Live --> Intent[Flush journal intent]
    Intent --> Apply[Recheck endpoints and perform action]
    Apply --> Outcome[Flush journal outcome]
    Outcome -->|Next pair| Live
    Outcome -->|Completed batch| Snapshot[Refresh scan and optional snapshot]
    Intent -.-> Recovery[Inspect journal and verify staged data]
    Outcome -.-> Recovery
```

| Responsibility | Change here | Verify with |
| --- | --- | --- |
| Local traversal, exclusions and hardlink peer discovery | `Dedup/LocalInventory.ps1` | Scan, BatchValidation |
| Drive response parsing, transport and inventory | `Cloud/DriveMetadata.ps1`, `RcloneClient.ps1`, `DriveInventory.ps1` | Scan and the executable rclone fixture |
| Digest grouping, disk queues and survivor ranking | `Dedup/DedupPipeline.ps1`, `HashEngine.ps1`, `SurvivorPolicy.ps1` | Scan |
| Strategy selection, comparison and plan columns | `Actions/ActionPlan.ps1` and `AutoPilot.ps1` | Actions, Explorer, AuditAndReview and contracts |
| Offline report and atomic CSV and HTML writes | `Dedup/HtmlReport.ps1` and `Core/ReportWriter.ps1` | Explorer, Scan and the portable lab |
| Batch conflicts, identity and capacity | `Actions/BatchValidation.ps1` | BatchValidation |
| Live evidence, execution and accounting | `Actions/LiveVerifier.ps1`, `ActionBatch.ps1` and the individual engines | Actions, Core.Native, Scan |
| Mutation lock, durable records and restore | `Core/Mutation.ps1`, `Core/WalManifest.ps1`, `Actions/Recovery.ps1` | Actions, Guardrails, Migration |
| Device inventory and cache operations | `Audit/StorageAudit.ps1`, `SmartTelemetry.ps1`, `DriveFsTools.ps1` | AuditAndReview |
| CLI dispatch and interactive confirmation | `Core/EntryPoint.ps1` and `UI/` | Guardrails, BatchValidation |

Paths in the table are relative to `src/`. Test names refer to `tests/<name>.Tests.ps1`.

## Approval and execution

A menu approval applies to the in-memory rows presented for review. Each separate CLI invocation selects its own plan. A CSV is a display artifact and is never read back as instructions.

Under the mutation lock, the executor reloads configuration and combines it with supplied safeguards. The resolver builds one path index per referenced group, ignores deleted entries and rejects ambiguous names. Windows paths use case-insensitive keys. Drive paths and object IDs retain case. The resolver tracks targets and survivors by file identity across rows and reserves the planned hardlink count before execution.

For a group of N entries and R rows, endpoint lookup previously searched the entries twice per row. The index needs N insertions and two lookups per row, trading additional memory for fewer path comparisons. This describes lookup work only. Peer checks, policy evaluation, file reads and network requests have separate costs.

| Failure point | What to expect |
| --- | --- |
| Repeated target, survivor selected as a target, blocked extension or insufficient link capacity | Validation stops before any file action. A preview CSV may exist. |
| A later pair has changed or become inaccessible | Earlier operations can remain committed. Inspect the journal path attached to the exception. |
| Interruption between intent and outcome | Recovery verifies the staged object and destination before offering a restore. A torn final record cannot authorize recovery. |
| Snapshot publication fails after successful actions | Inspect `ScanSnapshotError` and the journal. Rescan before making another plan. |

See [Operations and recovery](operations.md) for restore commands. The mutation mutex coordinates participating writers. Other programs can still change files, and another Drive client can modify a remote path between its final check and the Trash request.

## Maintenance boundaries

- Keep shared path and journal helpers independent of individual action engines. Place a new dependency earlier in the module list and run the [composition tests](development.md#add-a-module-file-to-the-portable-build).
- Preserve the seven public exports, CLI parameter contract and serialized schemas unless a change includes a compatibility plan. Exercise recovery with old journals before shipping a schema change.
- Treat the hash cache as an optimization. Keep full live verification even on a cache hit.
- Large scans still retain candidate indexes and groups in memory. Load testing should record peak working set as well as elapsed time. The Windows lab exercises real NTFS and simulated Drive responses. Live accounts, elevated hardware queries and physical cross-volume transfers require separate validation.
