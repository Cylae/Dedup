# Resume the Windows verification pass

Read state.json for the active branch and assignments and backlog.json for dependencies and acceptance commands. Use git status before editing. The baseline is the commit at the start of the autonomous directive. Preserve any concurrent user work.

The current host provides Windows PowerShell Core, Pester 5.9.2, PSScriptAnalyzer 1.25.0, Git for Windows and the .NET Framework compiler. No guest manager is available. The lab uses isolated pwsh processes and an extracted Git tree on native NTFS.

The orchestrator owns backlog updates. Report failed commands and independent verification to the orchestrator. Run the clean-room gate on a clean commit before writing DONE.json. Keep transient output in logs and last_report.json.
