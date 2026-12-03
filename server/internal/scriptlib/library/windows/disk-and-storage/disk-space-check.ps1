<#
.SYNOPSIS
Lists the free space of every fixed disk volume and fails when one has less than the threshold.

.DESCRIPTION
EasyRMM built-in script win.disk.space-check. Read-only.
Exit code 0: every volume has at least the threshold free. Exit code 1: at least one has less.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 99)]
    [int]$ThresholdPercent = 10
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$volumes = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3' | Where-Object { $_.Size -gt 0 } | Sort-Object -Property DeviceID)
if ($volumes.Count -eq 0) {
    Write-Output 'Result: this computer has no fixed disk volume with a drive letter.'
    exit 0
}

# @() keeps a single volume a list: one object alone has no Count in Windows PowerShell 5.1.
$rows = @($volumes | ForEach-Object {
    $freePercent = [math]::Round(100 * $_.FreeSpace / $_.Size, 1)
    [pscustomobject]@{
        Drive     = $_.DeviceID
        Label     = $_.VolumeName
        'Size GB' = [math]::Round($_.Size / 1GB, 1)
        'Free GB' = [math]::Round($_.FreeSpace / 1GB, 1)
        'Free %'  = $freePercent
        State     = if ($freePercent -lt $ThresholdPercent) { 'LOW' } else { 'ok' }
    }
})
Write-Table $rows
Write-Output ''

$low = @($rows | Where-Object { $_.State -eq 'LOW' })
if ($low.Count -gt 0) {
    Write-Output ('Result: below {0}% free: {1} ({2} of {3} checked).' -f $ThresholdPercent, (($low | ForEach-Object { $_.Drive }) -join ', '), $low.Count, $rows.Count)
    exit 1
}
Write-Output ('Result: no volume is below {0}% free ({1} checked).' -f $ThresholdPercent, $rows.Count)
exit 0
