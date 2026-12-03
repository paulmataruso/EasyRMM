<#
.SYNOPSIS
Starts a Microsoft Defender scan: a quick scan that is waited for, or with -Full a full scan in the background.

.DESCRIPTION
EasyRMM built-in script win.security.defender-scan. Changes the computer: Microsoft Defender scans it and deals
with what it finds as it is set to, usually by quarantine. A full scan keeps running after the script has ended.
Nothing else is touched and no restart is made.
Exit code 0: the quick scan finished (the Result line says what it found), or the full scan was started.
Exit code 1: the scan could not be started or did not finish.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Full
)

$ErrorActionPreference = 'Stop'
# A scan reports its progress, which has nowhere to go without a window.
$ProgressPreference = 'SilentlyContinue'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-14} {1}' -f ($Name + ':'), $Value)
}

function Format-Duration {
    param([timespan]$Span)
    if ($Span.TotalMinutes -ge 1) { '{0} min {1} s' -f [math]::Floor($Span.TotalMinutes), $Span.Seconds } else { '{0} s' -f [math]::Round($Span.TotalSeconds) }
}

$statusNames = @{
    0 = 'unknown'; 1 = 'DETECTED, not dealt with'; 2 = 'cleaned'; 3 = 'quarantined'; 4 = 'removed'; 5 = 'allowed'; 6 = 'blocked'
    102 = 'cleaning FAILED'; 103 = 'quarantine FAILED'; 104 = 'removal FAILED'; 105 = 'allowing failed'; 106 = 'abandoned'; 107 = 'blocking FAILED'
}
$severityNames = @{ 0 = 'unknown'; 1 = 'low'; 2 = 'moderate'; 4 = 'high'; 5 = 'severe' }

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
if ($null -eq $service -or -not (Get-Command -Name Start-MpScan -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Microsoft Defender is not installed on this computer; nothing was scanned.'
    exit 0
}
$status = $null
try { $status = Get-MpComputerStatus -ErrorAction Stop } catch { $status = $null }
if ($null -eq $status -or [string]$status.AMRunningMode -eq 'Not running') {
    # Defender's service is stopped where another product is the antivirus.
    $defenderGuid = '{D68DDC3A-831F-4FAE-9E44-DA132C1ACF46}'
    $othersOn = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
            Where-Object { $_.instanceGuid -ne $defenderGuid -and ([uint32]$_.productState -band 0xF000) -eq 0x1000 } |
            ForEach-Object { $_.displayName } | Sort-Object -Unique)
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: Microsoft Defender is off because another product is the antivirus ({0}); nothing was scanned.' -f ($othersOn -join ', '))
        exit 0
    }
    Write-Output ('Result: Microsoft Defender is not running (its service is {0}), so it cannot scan.' -f $service.State.ToLower())
    exit 1
}

$started = Get-Date

if ($Full) {
    # As a job, so that the script does not wait the hours a full scan takes: Defender's service goes on scanning
    # when this script has ended.
    $job = $null
    try {
        $job = Start-MpScan -ScanType FullScan -AsJob -ErrorAction Stop
    } catch {
        Write-Output ('Result: the full scan could not be started. Windows says: {0}' -f $_.Exception.Message.Trim())
        exit 1
    }
    # Give it a moment to refuse (another scan is running), and look for Defender's own record that it began:
    # event 1000, whose sixth value is the kind of scan (2 is a full scan).
    $recorded = $false
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline -and -not $recorded) {
        Start-Sleep -Seconds 2
        if ([string]$job.State -notin 'Running', 'NotStarted') { break }
        $filter = @{ LogName = 'Microsoft-Windows-Windows Defender/Operational'; Id = 1000; StartTime = $started.AddSeconds(-2) }
        $recorded = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 5 -ErrorAction SilentlyContinue | Where-Object { [string]$_.Properties[5].Value -eq '2' }).Count -gt 0
    }
    if ([string]$job.State -eq 'Failed') {
        $reason = @($job.ChildJobs | ForEach-Object { $_.JobStateInfo.Reason } | Where-Object { $_ } | ForEach-Object { $_.Message.Trim() }) -join ' '
        if (-not $reason) { $reason = 'no reason was given' }
        Write-Output ('Result: the full scan did not start. Windows says: {0}' -f $reason)
        exit 1
    }
    Write-Pair 'Scan' 'full'
    Write-Pair 'Started' $started.ToString('yyyy-MM-dd HH:mm')
    Write-Pair 'Definitions' $status.AntivirusSignatureVersion
    Write-Pair 'Recorded' $(if ($recorded) { 'yes, Defender logged the start of a full scan' } else { 'not yet in Defender''s log' })
    Write-Output ''
    Write-Output 'Result: a full scan was started and goes on in the background; it can take hours and slows the computer meanwhile. "Microsoft Defender check" shows when it finished, "Microsoft Defender detections" what it found.'
    exit 0
}

$failure = ''
try {
    Start-MpScan -ScanType QuickScan -ErrorAction Stop
} catch {
    $failure = '{0} ({1})' -f $_.Exception.Message.Trim(), $_.FullyQualifiedErrorId
}
$took = (Get-Date) - $started

Write-Pair 'Scan' 'quick'
Write-Pair 'Started' $started.ToString('yyyy-MM-dd HH:mm')
Write-Pair 'Took' (Format-Duration $took)
Write-Pair 'Definitions' $status.AntivirusSignatureVersion
Write-Output ''
if ($failure) {
    Write-Output ('Result: the quick scan did not finish. Windows says: {0}' -f $failure)
    exit 1
}

# What Defender detected, or dealt with, since the scan began.
$since = $started.AddSeconds(-5)
$detections = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Where-Object { $_.InitialDetectionTime -ge $since -or $_.LastThreatStatusChangeTime -ge $since })
if ($detections.Count -eq 0) {
    Write-Output ('Result: the quick scan finished in {0} and found no threat.' -f (Format-Duration $took))
    exit 0
}

$names = @{}
foreach ($threat in @(Get-MpThreat -ErrorAction SilentlyContinue)) { $names[[string]$threat.ThreatID] = $threat }
$rows = @($detections | Sort-Object -Property InitialDetectionTime | Select-Object -First 50 | ForEach-Object {
        $threat = $names[[string]$_.ThreatID]
        $resources = @($_.Resources | Where-Object { $_ })
        $where = if ($resources.Count -gt 0) { [string]$resources[0] -replace '^([a-z]+):_', '$1: ' } else { '' }
        if ($where.Length -gt 110) { $where = $where.Substring(0, 107) + '...' }
        if ($resources.Count -gt 1) { $where += ' (and {0} more)' -f ($resources.Count - 1) }
        $statusId = [int]$_.ThreatStatusID
        [pscustomobject]@{
            Threat   = if ($null -ne $threat) { $threat.ThreatName } else { 'threat {0}' -f $_.ThreatID }
            Severity = if ($null -ne $threat -and $severityNames.ContainsKey([int]$threat.SeverityID)) { $severityNames[[int]$threat.SeverityID] } else { 'unknown' }
            Status   = if ($statusNames.ContainsKey($statusId)) { $statusNames[$statusId] } else { 'status {0}' -f $statusId }
            Where    = $where
        }
    })
Write-Output '== Detected during the scan =='
Write-Table $rows
if ($detections.Count -gt $rows.Count) { Write-Output ('... and {0} more.' -f ($detections.Count - $rows.Count)) }
Write-Output ''
$open = @($detections | Where-Object { [int]$_.ThreatStatusID -in 0, 1, 102, 103, 104, 107 }).Count
$found = if ($detections.Count -eq 1) { '1 detection' } else { '{0} detections' -f $detections.Count }
$dealt = if ($open -eq 0) { 'all dealt with' } elseif ($open -eq 1) { '1 of them NOT dealt with' } else { '{0} of them NOT dealt with' -f $open }
Write-Output ('Result: the quick scan finished in {0} and FOUND {1}, {2}. Run "Microsoft Defender detections" for the whole picture.' -f (Format-Duration $took), $found, $dealt)
exit 0
