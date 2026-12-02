<#
.SYNOPSIS
Shows the state of Windows Server Backup: the last backup, the last successful one, the next one and the schedule, and fails when backups fail or are too old.

.DESCRIPTION
EasyRMM built-in script win.server.server-backup-check. Read-only.
Exit code 0: the last backup succeeded and the last successful one is not older than the limit; also when no
backup is scheduled, and when Windows Server Backup is not installed on this computer.
Exit code 1: a backup is scheduled and the last one failed, or the last successful one is older than the limit
or there is none; or Windows Server Backup cannot be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$MaxAgeDays = 2
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-22} {1}' -f ($Name + ':'), $Value)
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Test-Time {
    # Windows Server Backup gives a date in the year 1 or 1601 for "never".
    param($Time)
    ($Time -is [datetime]) -and ($Time.Year -gt 2000)
}

function Get-Text {
    # The first of these properties that the object has with a value, as text; '' when it has none of them.
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return '' }
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and "$($property.Value)".Trim() -ne '') { return "$($property.Value)".Trim() }
    }
    ''
}

if (-not (Get-Command -Name Get-WBSummary -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Windows Server Backup is not installed on this computer, so there is nothing to check.'
    exit 0
}

try {
    $summary = Get-WBSummary
} catch {
    Write-Output ('Result: Windows Server Backup did not answer: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}
# Without a schedule there is no policy: the cmdlet gives nothing, or says so with an error.
$policy = $null
try { $policy = Get-WBPolicy } catch { $policy = $null }

$now = Get-Date
$lastRan = Test-Time $summary.LastBackupTime
$lastFailed = $lastRan -and ([long]$summary.LastBackupResultHR -ne 0)
$hasSuccess = Test-Time $summary.LastSuccessfulBackupTime
$ageDays = $null
if ($hasSuccess) { $ageDays = [math]::Round(($now - $summary.LastSuccessfulBackupTime).TotalDays, 1) }

Write-Output '== Backups =='
if (-not $lastRan) {
    Write-Pair 'Last backup' 'none yet'
} elseif ($lastFailed) {
    $why = ("$($summary.DetailedMessage)" -replace '\s+', ' ').Trim()
    Write-Pair 'Last backup' ('{0}, FAILED with error 0x{1:X8}' -f (Format-When $summary.LastBackupTime), [int]$summary.LastBackupResultHR)
    if ($why -ne '') { Write-Output ('{0,-22} {1}' -f '', $why) }
} else {
    Write-Pair 'Last backup' ('{0}, succeeded' -f (Format-When $summary.LastBackupTime))
}
if ($hasSuccess) {
    $where = Get-Text $summary 'LastSuccessfulBackupTargetLabel', 'LastSuccessfulBackupTargetPath'
    $line = '{0} ({1} days ago)' -f (Format-When $summary.LastSuccessfulBackupTime), $ageDays
    if ($where -ne '') { $line += ', to ' + $where }
    Write-Pair 'Last successful one' $line
} else {
    Write-Pair 'Last successful one' 'none'
}
if (Test-Time $summary.NextBackupTime) { Write-Pair 'Next backup' (Format-When $summary.NextBackupTime) } else { Write-Pair 'Next backup' 'none planned' }
Write-Pair 'Versions kept' $summary.NumberOfVersions
$status = "$($summary.CurrentOperationStatus)"
if ($status -ne '' -and $status -ne 'NoOperationInProgress') { Write-Pair 'Running now' $status }
Write-Output ''

Write-Output '== Schedule =='
if ($null -eq $policy) {
    Write-Output 'No backup is scheduled.'
    Write-Output ''
    $tail = ''
    if ($lastRan) { $tail = ' The last backup, started by hand, was on {0}.' -f (Format-When $summary.LastBackupTime) }
    Write-Output ('Result: no backup is scheduled in Windows Server Backup on this computer.' + $tail)
    exit 0
}
$times = @($policy.Schedule | Where-Object { $_ -is [datetime] } | ForEach-Object { $_.ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture) } | Sort-Object)
$covers = @()
if ($policy.BMR) { $covers += 'bare metal recovery' }
if ($policy.SystemState) { $covers += 'system state' }
$volumes = @($policy.VolumesToBackup | ForEach-Object { Get-Text $_ 'MountPath', 'MountPoint', 'VolumeLabel' } | Where-Object { $_ })
if ($volumes.Count -gt 0) { $covers += 'volumes ' + ($volumes -join ', ') }
$files = @($policy.FilesSpecsToBackup | ForEach-Object { Get-Text $_ 'FileSpec', 'FilePath', 'FileName' } | Where-Object { $_ })
if ($files.Count -gt 0) { $covers += 'files and folders ' + (($files | Select-Object -First 10) -join ', ') }
$targets = @($policy.BackupTargets | ForEach-Object { Get-Text $_ 'Label', 'Path', 'TargetPath' } | Where-Object { $_ })
Write-Pair 'Every day at' $(if ($times.Count -gt 0) { $times -join ', ' } else { 'times not given' })
Write-Pair 'Covers' $(if ($covers.Count -gt 0) { $covers -join '; ' } else { 'not given' })
Write-Pair 'Target' $(if ($targets.Count -gt 0) { $targets -join ', ' } else { 'not given' })
Write-Output ''

$problems = @()
if ($lastFailed) { $problems += 'the last backup, on {0}, failed with error 0x{1:X8}' -f (Format-When $summary.LastBackupTime), [int]$summary.LastBackupResultHR }
if (-not $hasSuccess) {
    $problems += 'there is no successful backup yet'
} elseif ($ageDays -gt $MaxAgeDays) {
    $problems += 'the last successful backup is {0} days old, more than {1}' -f $ageDays, $MaxAgeDays
}
if ($problems.Count -gt 0) {
    Write-Output ('Result: ' + ($problems -join '; ') + '.')
    exit 1
}
Write-Output ('Result: the last backup, on {0}, succeeded; {1} versions are kept; the next one is {2}.' -f (Format-When $summary.LastBackupTime), $summary.NumberOfVersions, $(if (Test-Time $summary.NextBackupTime) { 'on ' + (Format-When $summary.NextBackupTime) } else { 'not planned' }))
exit 0
