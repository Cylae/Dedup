# Engineering progress

- Started from `68c40e7` on `autonomy/engineering-pass`. The workspace contains an existing Windows PowerShell module, C# Win32 calls, a packaged script, Pester suites, and hosted Windows verification.
- No repository mission file was present. The first workstreams cover runtime forensics, a shared verification gate, and automated invocation.

## Windows storage verification pass

The new pass starts at f8645d6 on autonomy/dedup-v3-verification. No mission file was present. A prior working-tree run passed 123 Pester tests, including the uncommitted PATH exclusion case. A separate clean-room run is required. Git for Windows provides Bash under its bin directory. The non-elevated host has one local NTFS volume. There is no Docker, Podman, QEMU, Windows Sandbox, Get-VM or VM management service. The lab will use the actual Windows kernel and fresh isolated processes.
