#Requires -Version 5.1
<#
.SYNOPSIS
Changes a NIC MAC address on an HVM VM through the Morpheus API.

.DESCRIPTION
Finds an instance or VM by name, lets you select its network interface, and
submits a resize request to set that interface's MAC address. The request may
restart the VM. The API endpoint must be trusted because the bearer token is
sent to that endpoint over HTTPS.

.PARAMETER VmName
Instance name, VM name, or VM hostname to search for.

.PARAMETER MacAddress
New unicast MAC address. Hyphens and colons are accepted as separators.

.PARAMETER Server
Morpheus API hostname, optional port, or HTTPS origin. Do not include a path.

.OUTPUTS
System.String status messages are written to the host. No pipeline objects are
returned.

.NOTES
Requires PowerShell 5.1 or later and an API token with permission to read the
target instance and submit its resize request.

.EXAMPLE
.\Set-HvmMac.ps1 -Server 'morpheus.example.com' -VmName 'RDS-Jumphost-01' -MacAddress '02:00:00:12:34:56'

.EXAMPLE
.\Set-HvmMac.ps1 -Server 'https://morpheus.example.com:8443' -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string]$VmName,
    [string]$MacAddress,
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Server
)
$ErrorActionPreference = 'Stop'
$headers = $null
$secureToken = $null
$token = $null

function Select-One {
    param([object[]]$Items, [string]$Prompt)
    $Items = @($Items)
    if ($Items.Count -eq 0) { throw "No options found: $Prompt" }
    if ($Items.Count -eq 1) { return $Items[0] }
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ('[{0}] {1}' -f ($i + 1), $Items[$i].Label)
    }
    while ($true) {
        $answer = Read-Host "$Prompt (1-$($Items.Count), or Q to cancel)"
        if ($answer -ieq 'q') { throw 'Cancelled by user.' }
        $number = 0
        if ([int]::TryParse($answer, [ref]$number) -and $number -ge 1 -and $number -le $Items.Count) {
            return $Items[$number - 1]
        }
        Write-Host 'Invalid selection.' -ForegroundColor Yellow
    }
}

try {
    if (-not $VmName) { $VmName = Read-Host 'Enter instance name or VM name' }
    if ([string]::IsNullOrWhiteSpace($VmName)) { throw 'VM name is required.' }
    if (-not $MacAddress) { $MacAddress = Read-Host 'Enter new MAC address (XX:XX:XX:XX:XX:XX)' }
    $MacAddress = $MacAddress.Trim().Replace('-', ':').ToLowerInvariant()
    if ($MacAddress -notmatch '^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$') { throw 'Invalid MAC address format.' }
    $firstOctet = [Convert]::ToInt32($MacAddress.Substring(0, 2), 16)
    if (($firstOctet -band 1) -ne 0) { throw 'A multicast or broadcast MAC address cannot be assigned.' }
    if ($MacAddress -eq '00:00:00:00:00:00') { throw 'An all-zero MAC address cannot be assigned.' }

    $serverInput = $Server.Trim()
    if ($serverInput -match '^[A-Za-z][A-Za-z0-9+.-]*://') {
        $serverUriInput = $serverInput
    } else {
        $serverUriInput = "https://$serverInput"
    }
    $serverUri = $null
    if (-not [Uri]::TryCreate($serverUriInput, [UriKind]::Absolute, [ref]$serverUri) -or
        $serverUri.Scheme -ne 'https' -or
        [string]::IsNullOrWhiteSpace($serverUri.Host) -or
        -not [string]::IsNullOrEmpty($serverUri.UserInfo) -or
        -not [string]::IsNullOrEmpty($serverUri.Query) -or
        -not [string]::IsNullOrEmpty($serverUri.Fragment) -or
        $serverUri.AbsolutePath -ne '/') {
        throw 'Server must be an HTTPS hostname, optional port, or HTTPS origin without a path, query, or credentials.'
    }
    $apiOrigin = $serverUri.GetLeftPart([UriPartial]::Authority)
    Write-Host "Morpheus API endpoint: $apiOrigin" -ForegroundColor Cyan
    $endpointConfirmation = Read-Host 'Type YES to trust this endpoint and continue'
    if ($endpointConfirmation.Trim() -ine 'YES') { throw 'Cancelled. No API token was requested.' }

    $secureToken = Read-Host 'Morpheus API token' -AsSecureString
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
    try {
        $token = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        $secureToken.Dispose()
        $secureToken = $null
    }
    if (-not $token) { throw 'API token is required.' }
    $headers = @{ Authorization = "Bearer $token"; Accept = 'application/json' }
    $token = $null
    $base = "$apiOrigin/api"

    Write-Host "Connecting to Morpheus and retrieving instances..." -ForegroundColor Cyan
    $instances = @()
    $offset = 0
    $pageSize = 100
    do {
        $page = Invoke-RestMethod -Method Get -Uri "$base/instances?max=$pageSize&offset=$offset" -Headers $headers -TimeoutSec 20
        $batch = @($page.instances | Where-Object { $null -ne $_ })
        $instances += $batch
        $offset += $batch.Count
        if ($offset -ge 10000 -and $batch.Count -eq $pageSize) { throw 'Instance search exceeded 10,000 results. Search was stopped.' }
    } while ($batch.Count -eq $pageSize)

    Write-Host "Found $($instances.Count) instances. Looking for '$VmName'..." -ForegroundColor Cyan
    # Fast path: resolve an exact instance name without inspecting every instance.
    $direct = @($instances | Where-Object { $_.name -ieq $VmName -or $_.displayName -ieq $VmName })
    if ($direct.Count -gt 0) {
        Write-Host "Matching instance name found. Loading its VMs..." -ForegroundColor Cyan
        $candidates = $direct
    } else {
        # A VM can have a different name from its parent instance. Inspect details
        # only when an instance-name match is unavailable.
        $candidates = $instances
        Write-Host 'No matching instance name. Searching VMs inside instances; this may take a while...' -ForegroundColor Yellow
    }
    $instanceMatches = @()
    $checked = 0
    foreach ($summary in $candidates) {
        $checked++
        Write-Progress -Activity 'Searching Morpheus VMs' -Status "Instance $checked of $($candidates.Count): $($summary.name)" -PercentComplete ([int](100 * $checked / [math]::Max(1,$candidates.Count)))
        if ($checked -eq 1 -or $checked % 10 -eq 0) {
            Write-Host "Checked $checked of $($candidates.Count) instances..."
        }
        try {
            $response = Invoke-RestMethod -Method Get -Uri "$base/instances/$($summary.id)" -Headers $headers -TimeoutSec 20
        } catch {
            $statusCode = $null
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            if ($statusCode -eq 404) {
                Write-Warning "Instance $($summary.id) no longer exists; skipping it."
                continue
            }
            throw
        }
        $instance = $response.instance
        if (-not $instance) { continue }
        $vms = @($instance.containerDetails | Where-Object { $null -ne $_ -and $null -ne $_.server })
        $instanceMatch = ($instance.name -ieq $VmName -or $instance.displayName -ieq $VmName)
        $vmMatches = @($vms | Where-Object { $_.server.name -ieq $VmName -or $_.name -ieq $VmName -or $_.server.hostname -ieq $VmName })
        if ($instanceMatch -or $vmMatches.Count -gt 0) {
            $instanceMatches += [pscustomobject]@{
                Label = "$($instance.name) (Instance $($instance.id), $($vms.Count) VMs)"
                Instance = $instance
                Vms = $vms
                ExactVms = $vmMatches
            }
        }
    }
    Write-Progress -Activity 'Searching Morpheus VMs' -Completed
    if ($instanceMatches.Count -eq 0) { throw "No instance or VM found with the exact name '$VmName'." }
    $choice = Select-One -Items $instanceMatches -Prompt 'Select instance'
    $instance = $choice.Instance
    $vms = @($choice.Vms)
    if ($choice.ExactVms.Count -gt 0) { $vms = @($choice.ExactVms) }
    $vmOptions = @($vms | ForEach-Object {
        [pscustomobject]@{
            Label = "$($_.server.name) (Server ID $($_.server.id), Container ID $($_.id))"
            Vm = $_
        }
    })
    $selectedVm = (Select-One -Items $vmOptions -Prompt 'Select VM').Vm
    $nics = @($selectedVm.server.interfaces | Where-Object { $null -ne $_ -and $null -ne $_.id })
    if ($nics.Count -eq 0) { throw 'No NICs found for the selected VM. No changes made.' }
    $nicOptions = @($nics | ForEach-Object {
        $networkName = if ($_.network) { $_.network.name } else { 'Unknown' }
        [pscustomobject]@{
            Label = "$($_.name) (NIC ID $($_.id), MAC $($_.macAddress), network $networkName, IP $($_.ipAddress))"
            Nic = $_
        }
    })
    $selectedNic = (Select-One -Items $nicOptions -Prompt 'Select NIC').Nic

    Write-Host "`nInstance: $($instance.name) [$($instance.id)]"
    Write-Host "VM:       $($selectedVm.server.name) [$($selectedVm.server.id)]"
    Write-Host "NIC:      $($selectedNic.name) [$($selectedNic.id)]"
    Write-Host "Old MAC:  $($selectedNic.macAddress)"
    Write-Host "New MAC:  $MacAddress"
    if ($selectedNic.macAddress -ieq $MacAddress) {
        Write-Host 'The MAC address is already set. No changes made.'
        return
    }
    Write-Host ''
    Write-Host 'WARNING: VM RECONFIGURATION' -ForegroundColor Yellow
    Write-Host 'Changing the MAC address may cause Morpheus to automatically restart the selected VM.' -ForegroundColor Yellow
    Write-Host 'Potential impact: temporary service interruption, network connectivity loss, and guest OS restart.' -ForegroundColor Yellow
    Write-Host 'Proceed only if a possible VM restart is acceptable.' -ForegroundColor Yellow
    Write-Host ''
    if (-not $PSCmdlet.ShouldProcess(
        "$($selectedVm.server.name)/$($selectedNic.name)",
        "Set MAC address to $MacAddress at $apiOrigin"
    )) {
        return
    }
    $confirmation = Read-Host 'Type YES to continue'
    if ($confirmation.Trim() -ine 'YES') { Write-Host 'Cancelled. No changes submitted.'; return }

    $body = @{ networkInterfaces = @(@{ id = [int64]$selectedNic.id; macAddress = $MacAddress }) } | ConvertTo-Json -Depth 5
    $result = Invoke-RestMethod -Method Put -Uri "$base/instances/$($instance.id)/resize" -Headers $headers -ContentType 'application/json' -Body $body -TimeoutSec 20
    if ($result.success -ne $true) { throw "API did not confirm the change: $($result | ConvertTo-Json -Depth 4)" }
    Write-Host 'API accepted the request. Verifying...' -ForegroundColor Cyan
    $verified = $false
    for ($attempt = 1; $attempt -le 12; $attempt++) {
        Start-Sleep -Seconds 5
        $check = Invoke-RestMethod -Method Get -Uri "$base/instances/$($instance.id)" -Headers $headers -TimeoutSec 20
        $vmAfter = @($check.instance.containerDetails | Where-Object { $_.server.id -eq $selectedVm.server.id }) | Select-Object -First 1
        $nicAfter = @($vmAfter.server.interfaces | Where-Object { $_.id -eq $selectedNic.id }) | Select-Object -First 1
        if ($nicAfter -and $nicAfter.macAddress -ieq $MacAddress) { $verified = $true; break }
    }
    if ($verified) {
        Write-Host "Success: Morpheus reports MAC $($nicAfter.macAddress) on $($selectedVm.server.name)/$($selectedNic.name)." -ForegroundColor Green
    } else {
        Write-Warning 'The request was accepted, but the new MAC could not be verified within 60 seconds. Check the job status and guest OS manually.'
    }
}
catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    if ($null -ne $headers) { $headers.Clear() }
    $token = $null
    if ($null -ne $secureToken) { $secureToken.Dispose() }
}
