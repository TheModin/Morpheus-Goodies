# Test HVM SCSI scan health

`Test-HVMScsiScanHealth.ps1` collects a point-in-time report of SCSI scan
processes, the Morpheus agent, and storage controller details on HVM hosts.
It reads host information; it does not initiate a SCSI scan or change storage.

## Requirements

- Windows with PowerShell 7 or later, `ssh.exe`, and clipboard access.
- SSH network access to each host using the same account and non-interactive
  authentication. Configure trusted host keys and SSH keys before running;
  `BatchMode=yes` disables interactive prompts.
- Permission to run `ps`, `uname`, `systemctl`, `lspci`, and `modinfo` on the
  hosts. SmartPQI details also require access to the current boot's kernel
  journal.

## Usage

From this directory, provide hostnames or IPv4 addresses and the SSH username:

```powershell
.\Test-HVMScsiScanHealth.ps1 -ComputerName 'hvm01.example.com', 'hvm02.example.com' -UserName 'operator'
```

The script checks hosts sequentially. It displays a color-coded report and
summary and replaces the local clipboard contents with the report table. SSH
and remote command errors are displayed separately. Clipboard output can
contain host and hardware information; review it before sharing.

## Interpreting the report

- **OK**: no matching scans, the agent is active, and the required commands
  succeeded.
- **WARNING**: a matching scan exists, the agent is not active, or a diagnostic
  command failed.
- **CRITICAL**: at least one matching scan is in uninterruptible sleep
  (`D` state).
- **SCAN ERROR**: the process listing failed, including when SSH fails; other
  checks are skipped for that host.

The scan count only includes running `tee` processes writing to paths matching
`/sys/class/scsi_host/host*/scan`; it is not a comprehensive storage health
check. Controller and firmware detection is best effort. Firmware is extracted
only for SmartPQI from the current boot's kernel journal, which may be large.
An unavailable value can appear as `Unknown` or `N/A`; investigate command
errors and verify findings on the host before taking action.
