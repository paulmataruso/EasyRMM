<#
.SYNOPSIS
Lists what Microsoft Defender detected in the last days and fails when a detection was not dealt with.

.DESCRIPTION
EasyRMM built-in script win.security.defender-detections-check. Read-only.
Exit code 0: nothing was detected, or every detection was dealt with, or Defender is not in use here.
Exit code 1: a detection is still open (not dealt with, or the action failed), or a threat is still active.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'

$maxRows = 100
$maxPaths = 3

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Defender's numbers for what became of a detection, and which of them mean it is still open.
$statusNames = @{
    0 = 'unknown'; 1 = 'DETECTED, not dealt with'; 2 = 'cleaned'; 3 = 'quarantined'; 4 = 'removed'; 5 = 'allowed'; 6 = 'blocked'
    102 = 'cleaning FAILED'; 103 = 'quarantine FAILED'; 104 = 'removal FAILED'; 105 = 'allowing failed'; 106 = 'abandoned'; 107 = 'blocking FAILED'
}
$openStatuses = 1, 102, 103, 104, 107
$severityNames = @{ 0 = 'unknown'; 1 = 'low'; 2 = 'moderate'; 4 = 'high'; 5 = 'severe' }

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
if ($null -eq $service -or -not (Get-Command -Name Get-MpThreatDetection -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Microsoft Defender is not installed on this computer; there is nothing to list.'
    exit 0
}

$all = $null
try {
    $all = @(Get-MpThreatDetection -ErrorAction Stop)
} catch {
    # Defender's service is stopped where another product is the antivirus; then it has detected nothing either.
    Write-Output ('Result: Microsoft Defender does not answer (its service is {0}), so it has no detections to list. Windows says: {1}' -f $service.State.ToLower(), $_.Exception.Message.Trim())
    exit 0
}

$since = (Get-Date).AddDays(-$Days)
$detections = @($all | Where-Object { $_.InitialDetectionTime -ge $since } | Sort-Object -Property InitialDetectionTime -Descending)
if ($detections.Count -eq 0) {
    Write-Output ('Result: Microsoft Defender detected nothing in the last {0} days.' -f $Days)
    exit 0
}

$threats = @{}
foreach ($threat in @(Get-MpThreat -ErrorAction SilentlyContinue)) { $threats[[string]$threat.ThreatID] = $threat }

function Get-ThreatName {
    param($Detection)
    $threat = $threats[[string]$Detection.ThreatID]
    if ($null -ne $threat -and $threat.ThreatName) { $threat.ThreatName } else { 'threat {0}' -f $Detection.ThreatID }
}

$rows = New-Object System.Collections.Generic.List[object]
foreach ($detection in @($detections | Select-Object -First $maxRows)) {
    $threat = $threats[[string]$detection.ThreatID]
    $statusId = [int]$detection.ThreatStatusID
    # A resource reads "file:_C:\folder\name"; show it as "file: C:\folder\name", and only the first few.
    $paths = @($detection.Resources | Where-Object { $_ } | ForEach-Object {
            $text = [string]$_ -replace '^([A-Za-z]+):_', '$1: '
            if ($text.Length -gt 120) { $text.Substring(0, 117) + '...' } else { $text }
        })
    $shown = @($paths | Select-Object -First $maxPaths)
    if ($paths.Count -gt $maxPaths) { $shown += '(and {0} more)' -f ($paths.Count - $maxPaths) }
    if ($shown.Count -eq 0) { $shown = @('') }
    $rows.Add([pscustomobject]@{
            When     = $detection.InitialDetectionTime.ToString('yyyy-MM-dd HH:mm')
            Threat   = Get-ThreatName $detection
            Severity = if ($null -ne $threat -and $severityNames.ContainsKey([int]$threat.SeverityID)) { $severityNames[[int]$threat.SeverityID] } else { 'unknown' }
            Status   = if ($statusNames.ContainsKey($statusId)) { $statusNames[$statusId] } else { 'status {0}' -f $statusId }
            User     = [string]$detection.DomainUser
            Where    = $shown[0]
        })
    # The further paths of the same detection, on rows of their own.
    foreach ($path in @($shown | Select-Object -Skip 1)) {
        $rows.Add([pscustomobject]@{ When = ''; Threat = ''; Severity = ''; Status = ''; User = ''; Where = $path })
    }
}

Write-Output ('== Detected by Microsoft Defender since {0} ==' -f $since.ToString('yyyy-MM-dd'))
Write-Table $rows
if ($detections.Count -gt $maxRows) { Write-Output ('... and {0} older detections.' -f ($detections.Count - $maxRows)) }
Write-Output ''

$open = @($detections | Where-Object { $openStatuses -contains [int]$_.ThreatStatusID })
# A threat Defender still counts as active on the computer, whatever became of the single detections.
$active = @($detections | ForEach-Object { $threats[[string]$_.ThreatID] } | Where-Object { $null -ne $_ -and $_.IsActive } | ForEach-Object { $_.ThreatName } | Sort-Object -Unique)
if ($active.Count -gt 0) {
    Write-Output ('Still active on this computer: {0}' -f ($active -join ', '))
    Write-Output ''
}

$found = if ($detections.Count -eq 1) { '1 detection' } else { '{0} detections' -f $detections.Count }
if ($open.Count -gt 0 -or $active.Count -gt 0) {
    $parts = @()
    if ($open.Count -gt 0) {
        $openNames = @($open | ForEach-Object { Get-ThreatName $_ } | Sort-Object -Unique)
        $parts += '{0} NOT dealt with ({1})' -f $open.Count, ($openNames -join ', ')
    }
    if ($active.Count -gt 0) { $parts += 'still active: {0}' -f ($active -join ', ') }
    Write-Output ('Result: {0} in the last {1} days; {2}.' -f $found, $Days, ($parts -join '; '))
    exit 1
}
Write-Output ('Result: {0} in the last {1} days, all dealt with.' -f $found, $Days)
exit 0
