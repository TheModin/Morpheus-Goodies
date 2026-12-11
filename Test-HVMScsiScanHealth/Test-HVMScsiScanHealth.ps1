#Requires -Version 7.0
<#
.SYNOPSIS
    Checks HVM storage controllers and SCSI scan health.

.DESCRIPTION
    Connects to HVM hosts using SSH and collects:
    - Kernel version
    - Storage controller and driver
    - Driver version and controller firmware
    - Morpheus Agent status
    - Total SCSI scan processes
    - Blocked SCSI scans (D-state)

    Displays a color-coded report and copies the results
    to the Windows clipboard.

    All remote operations are read-only.

.PARAMETER ComputerName
    DNS hostnames or IPv4 addresses of the HVM hosts.

.PARAMETER UserName
    SSH account used for all hosts.

.EXAMPLE
    .\Test-HVMScsiScanHealth.ps1 -ComputerName 'hvm01.example.com' -UserName 'operator'
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?$')]
    [string[]]$ComputerName,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z_][a-zA-Z0-9_.-]*\$?$')]
    [string]$UserName
)

$sshOptions = @(
    "-T",
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=10",
    "-o", "ServerAliveInterval=5",
    "-o", "ServerAliveCountMax=2"
)

function Invoke-HVMCommand {
    param(
        [string]$Target,
        [string]$Command
    )

    $output = @(
        & ssh.exe @sshOptions $Target $Command
    )

    return [pscustomobject]@{
        Output = $output
        ExitCode = $LASTEXITCODE
    }
}

function Get-StorageInfo {
    param(
        [string]$Target
    )

    $pci = Invoke-HVMCommand -Target $Target -Command "lspci -nnk"

    $controllers = @()
    $drivers = @()
    $inStorageController = $false

    foreach ($line in $pci.Output) {

        if ($line -match '^[0-9a-fA-F:.]+\s') {

            $inStorageController = $false

            if ($line -match 'RAID bus controller|Serial Attached SCSI controller|SATA controller|Non-Volatile memory controller') {

                $inStorageController = $true

                if ($line -match 'Smart Storage PQI|Smart Array') {
                    $controllers += "Smart Array PQI"
                }
                elseif ($line -match 'Volume Management Device') {
                    $controllers += "Intel VMD NVMe"
                }
                elseif ($line -match 'C620.*SSATA') {
                    $controllers += "Intel C620 SATA"
                }
                else {
                    $controllers += "Other Storage"
                }
            }
        }
        elseif ($inStorageController -and $line -match 'Kernel driver in use:\s*(.+)') {
            $drivers += $Matches[1].Trim()
        }
    }

    $controllers = @($controllers | Select-Object -Unique)
    $drivers = @($drivers | Select-Object -Unique)

    return [pscustomobject]@{
        Controller = if ($controllers.Count) {
            $controllers -join ", "
        } else {
            "Unknown"
        }

        Driver = if ($drivers.Count) {
            $drivers -join ", "
        } else {
            "Unknown"
        }

        Drivers = $drivers
        Available = $pci.ExitCode -eq 0
    }
}

function Get-DriverDetail {
    param(
        [string]$Target,
        [string[]]$Drivers
    )

    $versions = @()
    $firmware = "N/A"
    $available = $true

    foreach ($driver in $Drivers) {

        if ($driver -notmatch '^[a-zA-Z0-9_-]+$') {
            continue
        }

        $result = Invoke-HVMCommand `
            -Target $Target `
            -Command "modinfo -F version $driver"

        if ($result.ExitCode -ne 0) {
            $available = $false
        }

        $version = ($result.Output -join "").Trim()

        if ($version) {
            $versions += "${driver}:$version"
        }
    }

    if ($Drivers -contains "smartpqi") {
        $logResult = Invoke-HVMCommand `
            -Target $Target `
            -Command "journalctl -k -b --no-pager -q"

        if ($logResult.ExitCode -ne 0) {
            $available = $false
        }

        foreach ($line in $logResult.Output) {

            if ($line -match 'SmartPQI Driver \(v([^)]+)\)') {
                $version = $Matches[1]
                $versions = @($versions | Where-Object { $_ -notlike 'smartpqi:*' })
                $versions += "smartpqi:$version"
            }

            if ($line -match 'smartpqi.*Firmware version:\s*(\S+)') {
                $firmware = $Matches[1]
            }
        }
    }

    return [pscustomobject]@{
        DriverVersion = if ($versions.Count) {
            $versions -join ", "
        } else {
            "N/A"
        }

        Firmware = $firmware
        Available = $available
    }
}

function Get-ScanHealth {
    param(
        [string]$Target
    )

    $result = Invoke-HVMCommand `
        -Target $Target `
        -Command "ps -eo stat=,args="

    if ($result.ExitCode -ne 0) {
        return $null
    }

    $scans = @(
        $result.Output | Where-Object {
            $_ -match '^\s*\S+\s+(?:sudo\s+)?tee\s+/sys/class/scsi_host/host\d+/scan(?:\s|$)'
        }
    )

    $blocked = @(
        $scans | Where-Object {
            $_ -match '^\s*D'
        }
    )

    return [pscustomobject]@{
        Total = $scans.Count
        Blocked = $blocked.Count
    }
}

# ------------------------------------------------------------
# Collect data
# ------------------------------------------------------------

$results = foreach ($server in $ComputerName) {

    $hostName = $server
    $target = "$UserName@$server"

    Write-Host "Checking $hostName..." -ForegroundColor Cyan

    $scanHealth = Get-ScanHealth -Target $target

    if ($null -eq $scanHealth) {

        [pscustomobject]@{
            Host = $hostName
            Kernel = "N/A"
            Controller = "N/A"
            Driver = "N/A"
            DriverVersion = "N/A"
            Firmware = "N/A"
            Agent = "N/A"
            TotalScans = "N/A"
            BlockedScans = "N/A"
            Status = "SCAN ERROR"
        }

        continue
    }

    $kernelResult = Invoke-HVMCommand `
        -Target $target `
        -Command "uname -r"

    $agentResult = Invoke-HVMCommand `
        -Target $target `
        -Command "systemctl is-active morpheus-morphd"

    $kernel = ($kernelResult.Output -join "").Trim()
    $agent = ($agentResult.Output -join "").Trim()
    if (-not $kernel) { $kernel = "N/A" }
    if (-not $agent) { $agent = "N/A" }

    $storage = Get-StorageInfo -Target $target

    $driverDetails = Get-DriverDetail `
        -Target $target `
        -Drivers $storage.Drivers

    $status = if ($scanHealth.Blocked -gt 0) {
        "CRITICAL"
    }
    elseif ($scanHealth.Total -gt 0) {
        "WARNING"
    }
    elseif ($agentResult.ExitCode -ne 0 -or $agent -ne "active" -or
            $kernelResult.ExitCode -ne 0 -or -not $storage.Available -or
            -not $driverDetails.Available) {
        "WARNING"
    }
    else {
        "OK"
    }

    [pscustomobject]@{
        Host = $hostName
        Kernel = $kernel
        Controller = $storage.Controller
        Driver = $storage.Driver
        DriverVersion = $driverDetails.DriverVersion
        Firmware = $driverDetails.Firmware
        Agent = $agent
        TotalScans = $scanHealth.Total
        BlockedScans = $scanHealth.Blocked
        Status = $status
    }
}

# ------------------------------------------------------------
# Display color-coded report
# ------------------------------------------------------------

Write-Host ""
Write-Host "HVM STORAGE & SCSI SCAN HEALTH REPORT" -ForegroundColor Cyan
Write-Host "Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor DarkGray
Write-Host ""

$columns = @(
    "Host",
    "Kernel",
    "Controller",
    "Driver",
    "DriverVersion",
    "Firmware",
    "Agent",
    "TotalScans",
    "BlockedScans",
    "Status"
)

# Calculate column widths
$widths = @{}

foreach ($column in $columns) {

    $maxLength = $column.Length

    foreach ($row in $results) {
        $length = ([string]$row.$column).Length

        if ($length -gt $maxLength) {
            $maxLength = $length
        }
    }

    $widths[$column] = $maxLength + 2
}

function Format-HealthRow {
    param($Row)

    $line = ""

    foreach ($column in $columns) {
        $value = [string]$Row.$column
        $line += $value.PadRight($widths[$column])
    }

    return $line
}

$header = Format-HealthRow -Row ([pscustomobject]@{
    Host = "Host"
    Kernel = "Kernel"
    Controller = "Controller"
    Driver = "Driver"
    DriverVersion = "DriverVersion"
    Firmware = "Firmware"
    Agent = "Agent"
    TotalScans = "TotalScans"
    BlockedScans = "BlockedScans"
    Status = "Status"
})

$separator = "-" * $header.Length

Write-Host $header -ForegroundColor White
Write-Host $separator -ForegroundColor DarkGray

foreach ($row in $results) {

    $color = switch ($row.Status) {
        "OK"        { "Green" }
        "WARNING"   { "Yellow" }
        "CRITICAL"  { "Red" }
        "SCAN ERROR" { "Red" }
        default     { "Gray" }
    }

    Write-Host (Format-HealthRow -Row $row) -ForegroundColor $color
}

Write-Host $separator -ForegroundColor DarkGray

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------

$okCount = @($results | Where-Object Status -eq "OK").Count
$warningCount = @($results | Where-Object Status -eq "WARNING").Count
$criticalCount = @($results | Where-Object Status -eq "CRITICAL").Count
$errorCount = @($results | Where-Object Status -eq "SCAN ERROR").Count

Write-Host ""
Write-Host "SUMMARY" -ForegroundColor Cyan

Write-Host "OK:        $okCount" -ForegroundColor Green
Write-Host "Warnings:  $warningCount" -ForegroundColor Yellow
Write-Host "Critical:  $criticalCount" -ForegroundColor Red
Write-Host "Scan errors: $errorCount" -ForegroundColor Red

# ------------------------------------------------------------
# Clipboard
# ------------------------------------------------------------

$clipboardText = $results |
    Select-Object $columns |
    Format-Table -AutoSize |
    Out-String -Width 400

Set-Clipboard -Value $clipboardText

Write-Host ""
Write-Host "Report copied to clipboard." -ForegroundColor Cyan