<#
.SYNOPSIS
Shows the state and start type of the services that updating Windows needs, and fails when one is disabled.

.DESCRIPTION
EasyRMM built-in script win.updates.update-services-check. Read-only.
Looks at Windows Update, Background Intelligent Transfer, Cryptographic Services, Windows Modules Installer,
Update Orchestrator and Delivery Optimization, and shows how much the update download folder holds. A service
that is stopped is fine: most of these run only while there is work.
Exit code 0: none of the services is disabled. Exit code 1: one is disabled, or one of the first four is missing.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The services by their fixed names; the names shown are the same on every Windows, whatever its language.
# Every Windows has the first four; the last two came with Windows 10.
$wanted = @(
    [pscustomobject]@{ Name = 'wuauserv'; Label = 'Windows Update'; Always = $true }
    [pscustomobject]@{ Name = 'BITS'; Label = 'Background Intelligent Transfer'; Always = $true }
    [pscustomobject]@{ Name = 'CryptSvc'; Label = 'Cryptographic Services'; Always = $true }
    [pscustomobject]@{ Name = 'TrustedInstaller'; Label = 'Windows Modules Installer'; Always = $true }
    [pscustomobject]@{ Name = 'UsoSvc'; Label = 'Update Orchestrator'; Always = $false }
    [pscustomobject]@{ Name = 'DoSvc'; Label = 'Delivery Optimization'; Always = $false }
)
$filter = ($wanted | ForEach-Object { "Name = '{0}'" -f $_.Name }) -join ' OR '
$installed = @{}
foreach ($service in @(Get-CimInstance -ClassName Win32_Service -Filter $filter)) { $installed["$($service.Name)".ToLowerInvariant()] = $service }

$problems = @()
$rows = @(foreach ($item in $wanted) {
        $service = $installed[$item.Name.ToLowerInvariant()]
        if ($null -eq $service) {
            if ($item.Always) { $problems += '{0} ({1}) is missing' -f $item.Label, $item.Name }
            [pscustomobject]@{ Service = $item.Label; Name = $item.Name; State = if ($item.Always) { 'MISSING' } else { 'not on this Windows' }; Starts = '' }
            continue
        }
        $triggered = Test-Path -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}\TriggerInfo' -f $item.Name)
        $starts = switch ("$($service.StartMode)") {
            'Auto' { if ($service.DelayedAutoStart) { 'with Windows, delayed' } else { 'with Windows' } }
            'Manual' { if ($triggered) { 'when needed (by a trigger)' } else { 'when needed' } }
            'Disabled' { 'DISABLED' }
            default { "$($service.StartMode)" }
        }
        if ($service.StartMode -eq 'Disabled') { $problems += '{0} ({1}) is disabled' -f $item.Label, $item.Name }
        [pscustomobject]@{ Service = $item.Label; Name = $item.Name; State = "$($service.State)".ToLowerInvariant(); Starts = $starts }
    })

Write-Output '== Services that updating needs =='
Write-Table $rows
Write-Output ''

# What Windows Update has downloaded and not yet cleared away. Counted up to a limit, so that it always ends.
$folder = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
$limit = 50000
$holds = 'does not exist'
if ([System.IO.Directory]::Exists($folder)) {
    $files = @(Get-ChildItem -LiteralPath $folder -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First ($limit + 1))
    $bytes = ($files | Select-Object -First $limit | Measure-Object -Property Length -Sum).Sum
    if ($null -eq $bytes) { $bytes = 0 }
    $size = if ($bytes -ge 1GB) { '{0} GB' -f [math]::Round($bytes / 1GB, 1) } else { '{0} MB' -f [math]::Round($bytes / 1MB) }
    $holds = if ($files.Count -gt $limit) { 'holds more than {0} in more than {1} files' -f $size, $limit } else { 'holds {0} in {1} files' -f $size, $files.Count }
}
Write-Output '== Update download folder =='
Write-Output ('{0} {1}.' -f $folder, $holds)
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: {0}. Updates cannot be installed until that is put right.' -f ($problems -join '; '))
    exit 1
}
Write-Output ('Result: none of the services that updating needs is disabled ({0} looked at); the download folder {1}.' -f $installed.Count, $holds)
exit 0
