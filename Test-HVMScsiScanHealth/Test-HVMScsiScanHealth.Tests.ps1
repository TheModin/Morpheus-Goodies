#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'Test-HVMScsiScanHealth.ps1'

function ssh.exe {
    $global:LASTEXITCODE = 0
    $script:sshCalls++

    if ($args[-1].Contains("`r")) {
        throw 'Remote shell command contains carriage returns.'
    }

    if ($script:scenario -eq 'password') {
        if ($args -notcontains 'BatchMode=no' -or
            $args -notcontains 'PreferredAuthentications=keyboard-interactive,password' -or
            $args -notcontains 'PubkeyAuthentication=no' -or
            $args -notcontains 'StrictHostKeyChecking=yes' -or
            $args -contains 'BatchMode=yes') {
            throw 'Incorrect SSH options for password authentication.'
        }
    }
    elseif ($args -notcontains 'BatchMode=yes' -or $args -contains 'BatchMode=no') {
        throw 'Default SSH authentication must remain non-interactive.'
    }

    if ($script:scenario -eq 'ssh-error') {
        $global:LASTEXITCODE = 255
        return
    }

    Write-Section -Name 'scan' -Lines @(
        if ($script:scenario -eq 'blocked') { 'D tee /sys/class/scsi_host/host0/scan' }
        if ($script:scenario -eq 'scan-running') { 'S tee /sys/class/scsi_host/host0/scan' }
    ) -ExitCode ([int]($script:scenario -eq 'scan-error'))
    Write-Section -Name 'kernel' -Lines @('test-kernel') -ExitCode 0
    Write-Section -Name 'agent' -Lines @('active') -ExitCode 0
    if ($script:scenario -eq 'incomplete') { return }
    $pci = if ($script:scenario -eq 'pci-error') { @() } else {
        @(
            '01:00.0 RAID bus controller: Smart Array'
            '    Kernel driver in use: smartpqi'
            '02:00.0 Non-Volatile memory controller: Example'
            '    Kernel driver in use: nvme'
        )
    }
    Write-Section -Name 'pci' -Lines $pci -ExitCode ([int]($script:scenario -eq 'pci-error'))
    Write-Section -Name 'driver_list' -Lines @() -ExitCode 0
    if ($script:scenario -ne 'pci-error') {
        Write-Section -Name 'driver:smartpqi' -Lines @('1.0') -ExitCode 0
        Write-Section -Name 'driver:nvme' -Lines @('2.0') -ExitCode ([int]($script:scenario -eq 'modinfo-error'))
        Write-Section -Name 'journal' -Lines @('SmartPQI Driver (v1.1)', 'smartpqi Firmware version: 3.0') -ExitCode 0
    }
}

function Write-Section {
    param([string]$Name, [string[]]$Lines, [int]$ExitCode)
    "HVM_HEALTH_BEGIN:$Name"
    $Lines
    "HVM_HEALTH_END:${Name}:$ExitCode"
}

function Set-Clipboard {
    param([string]$Value)
    $script:clipboard = $Value
}

function Test-Scenario {
    param([string]$Scenario, [string]$ExpectedStatus, [string[]]$Hosts = @('hvm01.example.com'))

    $script:scenario = $Scenario
    $script:sshCalls = 0
    . $scriptPath -ComputerName $Hosts -UserName 'operator' -PasswordAuthentication:($Scenario -eq 'password')

    if ($script:sshCalls -ne $Hosts.Count) {
        throw "Expected one SSH connection per host for $Scenario."
    }
    if ($results.Count -ne $Hosts.Count -or @($results | Where-Object Status -ne $ExpectedStatus).Count -gt 0) {
        throw "Unexpected status for ${Scenario}: $($results.Status -join ', ')"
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
Test-Scenario -Scenario 'password' -ExpectedStatus 'OK' -Hosts @('hvm01.example.com', 'hvm02.example.com')
Test-Scenario -Scenario 'blocked' -ExpectedStatus 'CRITICAL'
Test-Scenario -Scenario 'scan-running' -ExpectedStatus 'WARNING'
Test-Scenario -Scenario 'scan-error' -ExpectedStatus 'SCAN ERROR'
Test-Scenario -Scenario 'ssh-error' -ExpectedStatus 'SCAN ERROR'
Test-Scenario -Scenario 'incomplete' -ExpectedStatus 'SCAN ERROR'
Test-Scenario -Scenario 'pci-error' -ExpectedStatus 'WARNING'
Test-Scenario -Scenario 'modinfo-error' -ExpectedStatus 'WARNING'

$originalScriptPath = $scriptPath
$temporaryScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) "$([guid]::NewGuid()).ps1"
try {
    $scriptText = [System.IO.File]::ReadAllText($originalScriptPath) -replace "`r?`n", "`r`n"
    [System.IO.File]::WriteAllText($temporaryScriptPath, $scriptText)
    $scriptPath = $temporaryScriptPath
    Test-Scenario -Scenario 'password' -ExpectedStatus 'OK'
}
finally {
    $scriptPath = $originalScriptPath
    Remove-Item -LiteralPath $temporaryScriptPath -ErrorAction SilentlyContinue
}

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
