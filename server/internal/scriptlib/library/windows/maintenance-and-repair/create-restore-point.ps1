<#
.SYNOPSIS
Creates a System Restore point, to go back to if a change that follows goes wrong.

.DESCRIPTION
EasyRMM built-in script win.repair.create-restore-point. Changes the computer: a restore point is created (a shadow
copy of the system drive, which takes some of the space set aside for them). Nothing else is touched and no restart
is needed. System Protection is not turned on where it is off.
Exit code 0: the restore point was created, or Windows kept to one it made a short while ago, or this is Windows
Server, which has none. Exit code 1: System Protection is off, or Windows did not create the restore point.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(1, 64)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9 .,_()#+:-]*$')]
    [string]$Description = 'EasyRMM'
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# The restore points Windows has, newest first, with the time each was made.
function Get-RestorePoint {
    $points = @()
    try { $points = @(Get-CimInstance -Namespace 'root/default' -ClassName SystemRestore -ErrorAction Stop) } catch { $points = @() }
    foreach ($point in ($points | Sort-Object -Property SequenceNumber -Descending)) {
        $created = $null
        try { $created = [System.Management.ManagementDateTimeConverter]::ToDateTime([string]$point.CreationTime) } catch { $created = $null }
        [pscustomobject]@{ Number = [int]$point.SequenceNumber; Created = $created; Description = [string]$point.Description }
    }
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem
if ($os.ProductType -ne 1) {
    Write-Output 'Result: this is Windows Server, which has no System Restore; there is nothing to create.'
    exit 0
}

$systemDrive = $env:SystemDrive
$settings = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -ErrorAction SilentlyContinue
$policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore' -ErrorAction SilentlyContinue
# Windows lists the volumes System Protection is on for here, as \\?\Volume{...}\:(C:).
$clients = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients' -ErrorAction SilentlyContinue
$protected = @()
if ($clients) {
    $protected = @(@($clients.'{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}') | Where-Object { $_ -match '\(([A-Za-z]:)\)' } | ForEach-Object { $Matches[1].ToUpperInvariant() })
}
$byPolicy = [bool]($policy -and $policy.DisableSR -eq 1)
$isOn = (-not $byPolicy) -and $settings -and ($settings.RPSessionInterval -eq 1) -and ($protected -contains $systemDrive.ToUpperInvariant())

Write-Output '== System Protection =='
Write-Pair 'For drive' $systemDrive
Write-Pair 'State' $(if ($byPolicy) { 'off, by policy' } elseif ($isOn) { 'on' } else { 'off' })
$before = @(Get-RestorePoint)
Write-Pair 'Restore points' $before.Count
if ($before.Count -gt 0 -and $before[0].Created) {
    Write-Pair 'Newest' ('{0}  {1}' -f $before[0].Created.ToString('yyyy-MM-dd HH:mm'), $before[0].Description)
}
Write-Output ''

if (-not $isOn) {
    $why = if ($byPolicy) { 'a policy turns System Restore off' } else { 'System Protection is off for {0}' -f $systemDrive }
    Write-Output ('Result: no restore point was created: {0}. This script does not turn it on.' -f $why)
    exit 1
}

# Windows makes no second restore point within a time it keeps in the registry (24 hours unless set otherwise):
# it then says so as a warning and does nothing. Whether there is a new one shows in the list afterwards.
$frequency = 1440
if ($null -ne $settings.SystemRestorePointCreationFrequency) { $frequency = [int]$settings.SystemRestorePointCreationFrequency }
$highest = if ($before.Count -gt 0) { $before[0].Number } else { 0 }
$failure = ''
$warned = @()
try {
    Checkpoint-Computer -Description $Description -RestorePointType MODIFY_SETTINGS -ErrorAction Stop -WarningAction SilentlyContinue -WarningVariable warned
} catch {
    $failure = (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()
}
$after = @(Get-RestorePoint)
$new = @($after | Where-Object { $_.Number -gt $highest }) | Select-Object -First 1

Write-Output '== Outcome =='
if ($new) {
    Write-Pair 'Created' ('number {0}, {1}, "{2}"' -f $new.Number, $(if ($new.Created) { $new.Created.ToString('yyyy-MM-dd HH:mm') } else { 'just now' }), $new.Description)
    Write-Output ''
    Write-Output ('Result: the restore point "{0}" was created (number {1}).' -f $new.Description, $new.Number)
    exit 0
}
if ($failure) {
    Write-Pair 'Windows refused' $failure
    Write-Output ''
    Write-Output ('Result: no restore point was created: {0}' -f $failure)
    exit 1
}
$age = $null
if ($before.Count -gt 0 -and $before[0].Created) { $age = [math]::Round(((Get-Date) - $before[0].Created).TotalMinutes) }
if ($null -ne $age -and $age -lt $frequency) {
    Write-Pair 'Created' 'none'
    Write-Pair 'Why' ('Windows makes one restore point in {0} minutes at most, and the newest is {1} minutes old' -f $frequency, $age)
    Write-Output ''
    Write-Output ('Result: no new restore point was created: Windows keeps to the one from {0} ("{1}"), which is less than {2} hours old.' -f $before[0].Created.ToString('yyyy-MM-dd HH:mm'), $before[0].Description, [math]::Round($frequency / 60))
    exit 0
}
$warning = (@($warned | ForEach-Object { "$_" }) -join ' ').Trim()
Write-Pair 'Created' 'none'
if ($warning) { Write-Pair 'Windows said' $warning }
Write-Output ''
Write-Output 'Result: no restore point was created, and Windows gave no reason. Look at the event log (source System Restore, VSS).'
exit 1
