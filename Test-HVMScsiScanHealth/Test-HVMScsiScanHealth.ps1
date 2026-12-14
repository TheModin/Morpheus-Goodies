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

.PARAMETER PasswordAuthentication
    Allow SSH to prompt for password or keyboard-interactive authentication.
    The script opens one SSH connection per host.

.EXAMPLE
    .\Test-HVMScsiScanHealth.ps1 -ComputerName 'hvm01.example.com' -UserName 'operator'

.EXAMPLE
    .\Test-HVMScsiScanHealth.ps1 -ComputerName 'hvm01.example.com' -UserName 'operator' -PasswordAuthentication
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?$')]
    [string[]]$ComputerName,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z_][a-zA-Z0-9_.-]*\$?$')]
    [string]$UserName,

    [Parameter()]
    [switch]$PasswordAuthentication
)

$sshOptions = @(
    "-T",
    "-o", "ConnectTimeout=10",
    "-o", "ServerAliveInterval=5",
    "-o", "ServerAliveCountMax=2"
)

if ($PasswordAuthentication.IsPresent) {
    $sshOptions += @(
        "-o", "BatchMode=no",
        "-o", "PreferredAuthentications=keyboard-interactive,password",
        "-o", "PubkeyAuthentication=no",
        "-o", "StrictHostKeyChecking=yes"
    )
}
else {
    $sshOptions += @("-o", "BatchMode=yes")
}

$remoteScript = @'
LC_ALL=C
export LC_ALL

run_section() {
    name=$1
    shift
    printf 'HVM_HEALTH_BEGIN:%s\n' "$name"
    "$@"
    rc=$?
    printf '\nHVM_HEALTH_END:%s:%s\n' "$name" "$rc"
}

run_section scan ps -eo stat=,args=
run_section kernel uname -r
run_section agent systemctl is-active morpheus-morphd

pci=$(lspci -nnk)
pci_rc=$?
printf 'HVM_HEALTH_BEGIN:pci\n%s\nHVM_HEALTH_END:pci:%s\n' "$pci" "$pci_rc"

drivers=$(printf '%s\n' "$pci" | awk '
    /^[[:xdigit:]:.]+[[:space:]]/ {
        storage = /RAID bus controller|Serial Attached SCSI controller|SATA controller|Non-Volatile memory controller/
    }
    storage && /Kernel driver in use:/ {
        sub(/^.*Kernel driver in use:[[:space:]]*/, "")
        if (!seen[$0]++) print
    }
')
drivers_rc=$?
printf 'HVM_HEALTH_BEGIN:driver_list\n%s\nHVM_HEALTH_END:driver_list:%s\n' "$drivers" "$drivers_rc"

for driver in $drivers; do
    case "$driver" in
        ''|-*|*[!a-zA-Z0-9_-]*) continue ;;
    esac
    run_section "driver:$driver" modinfo -F version "$driver"
    if [ "$driver" = smartpqi ]; then
        run_section journal journalctl -k -b --no-pager -q
    fi
done
'@

$remoteScript = $remoteScript.Replace("`r`n", "`n")

function Invoke-HVMCollection {
    param(
        [string]$Target
    )

    $output = @(& ssh.exe @sshOptions $Target $remoteScript)
    if ($LASTEXITCODE -ne 0) {
        return $null
    }

    $sections = @{}
    $name = $null
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $output) {
        if ($line -match '^HVM_HEALTH_BEGIN:([a-zA-Z0-9_:-]+)$') {
            if ($null -ne $name -or $sections.ContainsKey($Matches[1])) {
                return $null
            }
            $name = $Matches[1]
            $lines.Clear()
        }
        elseif ($line -match '^HVM_HEALTH_END:([a-zA-Z0-9_:-]+):([0-9]+)$') {
            if ($null -eq $name -or $name -ne $Matches[1]) {
                return $null
            }
            $sections[$name] = [pscustomobject]@{
                Output = @($lines.ToArray())
                ExitCode = [int]$Matches[2]
            }
            $name = $null
        }
        elseif ($null -ne $name) {
            $lines.Add($line)
        }
        elseif ($line.Trim()) {
            return $null
        }
    }
    if ($null -ne $name -or @('scan', 'kernel', 'agent', 'pci', 'driver_list').Where({
        -not $sections.ContainsKey($_)
    }).Count -gt 0) {
        return $null
    }
    return $sections
}

function Get-StorageInfo {
    param(
        [hashtable]$Sections
    )

    $pci = $Sections['pci']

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
        Available = $pci.ExitCode -eq 0 -and $Sections['driver_list'].ExitCode -eq 0
    }
}

function Get-DriverDetail {
    param(
        [hashtable]$Sections,
        [string[]]$Drivers
    )

    $versions = @()
    $firmware = "N/A"
    $available = $true

    foreach ($driver in $Drivers) {

        if ($driver -notmatch '^[a-zA-Z0-9_-]+$') {
            continue
        }

        $result = $Sections["driver:$driver"]

        if ($null -eq $result -or $result.ExitCode -ne 0) {
            $available = $false
            continue
        }

        $version = ($result.Output -join "").Trim()

        if ($version) {
            $versions += "${driver}:$version"
        }
    }

    if ($Drivers -contains "smartpqi") {
        $logResult = $Sections['journal']

        if ($null -eq $logResult -or $logResult.ExitCode -ne 0) {
            $available = $false
        }

        foreach ($line in @($logResult.Output)) {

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
        [hashtable]$Sections
    )

    $result = $Sections['scan']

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

    $sections = Invoke-HVMCollection -Target $target
    $scanHealth = if ($null -ne $sections) { Get-ScanHealth -Sections $sections }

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

    $kernelResult = $sections['kernel']
    $agentResult = $sections['agent']

    $kernel = ($kernelResult.Output -join "").Trim()
    $agent = ($agentResult.Output -join "").Trim()
    if (-not $kernel) { $kernel = "N/A" }
    if (-not $agent) { $agent = "N/A" }

    $storage = Get-StorageInfo -Sections $sections

    $driverDetails = Get-DriverDetail `
        -Sections $sections `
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