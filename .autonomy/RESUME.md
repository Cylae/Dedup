# Resume the engineering pass

Use `git status --short --branch` to confirm the checkout, then read `backlog.json` in dependency order. `state.json` records the baseline and the scope of each workstream. `../PROGRESS.md` records verified milestones.

Record new findings in the backlog before making changes and retain the failing command and observed result in the progress record. Mark a task verified after an independent check. Run the full gate on a clean commit. The gate writes `last_report.json` in this directory.

The project requires Windows and PowerShell 7.4 or later. The fixture suite uses temporary local files, real Win32 and Robocopy operations, and a compiled rclone process fixture. Hosted Windows provides a separate machine for CI.
