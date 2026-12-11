#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'Test-HVMScsiScanHealth.ps1'

function ssh.exe {
    $global:LASTEXITCODE = 0
    $command = $args[-1]

    switch ($command) {
        'ps -eo stat=,args=' {
            if ($script:scenario -eq 'scan-error') {
                $global:LASTEXITCODE = 1
            }
            elseif ($script:scenario -eq 'blocked') {
                'D tee /sys/class/scsi_host/host0/scan'
            }
            elseif ($script:scenario -eq 'scan-running') {
                'S tee /sys/class/scsi_host/host0/scan'
            }
        }
        'uname -r' { 'test-kernel' }
        'systemctl is-active morpheus-morphd' { 'active' }
        'lspci -nnk' {
            if ($script:scenario -eq 'pci-error') {
                $global:LASTEXITCODE = 1
            }
            else {
                '01:00.0 RAID bus controller: Smart Array'
                '    Kernel driver in use: smartpqi'
                '02:00.0 Non-Volatile memory controller: Example'
                '    Kernel driver in use: nvme'
            }
        }
        'modinfo -F version smartpqi' { '1.0' }
        'modinfo -F version nvme' {
            if ($script:scenario -eq 'modinfo-error') {
                $global:LASTEXITCODE = 1
            }
            else {
                '2.0'
            }
        }
        'journalctl -k -b --no-pager -q' {
            'SmartPQI Driver (v1.1)'
            'smartpqi Firmware version: 3.0'
        }
        default { throw "Unexpected command: $command" }
    }
}

function Set-Clipboard {
    param([string]$Value)
    $script:clipboard = $Value
}

function Test-Scenario {
    param([string]$Scenario, [string]$ExpectedStatus)

    $script:scenario = $Scenario
    . $scriptPath -ComputerName 'hvm01.example.com' -UserName 'operator'

    if ($results.Count -ne 1 -or $results[0].Status -ne $ExpectedStatus) {
        throw "Unexpected status for ${Scenario}: $($results[0].Status)"
    }
    if ($Scenario -eq 'success' -and
        ($results[0].DriverVersion -notmatch 'smartpqi:1\.1' -or
         $results[0].DriverVersion -notmatch 'nvme:2\.0')) {
        throw 'Driver versions were not retained.'
    }
    if ($script:clipboard -notmatch [regex]::Escape($ExpectedStatus)) {
        throw "Clipboard report is missing $ExpectedStatus."
    }
}

Test-Scenario -Scenario 'success' -ExpectedStatus 'OK'
Test-Scenario -Scenario 'blocked' -ExpectedStatus 'CRITICAL'
Test-Scenario -Scenario 'scan-running' -ExpectedStatus 'WARNING'
Test-Scenario -Scenario 'scan-error' -ExpectedStatus 'SCAN ERROR'
Test-Scenario -Scenario 'pci-error' -ExpectedStatus 'WARNING'
Test-Scenario -Scenario 'modinfo-error' -ExpectedStatus 'WARNING'

$rejected = $false
try {
    & $scriptPath -ComputerName '-invalid' -UserName 'operator'
}
catch {
    if ($_.FullyQualifiedErrorId -notlike 'ParameterArgumentValidationError*') {
        throw
    }
    $rejected = $true
}
if (-not $rejected) {
    throw 'Invalid hostname was accepted.'
}
Write-Output 'All tests passed.'
