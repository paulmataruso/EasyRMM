<#
.SYNOPSIS
Shows the size, limit and retention of the System, Application and Security logs and of the largest other event logs.

.DESCRIPTION
EasyRMM built-in script win.logs.event-log-sizes. Read-only.
Exit code 0 always, unless the event logs cannot be listed at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The most other logs listed.
$maxOthers = 30

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-OldestTime {
    # The time of the oldest event a log still holds; nothing when the log is empty or cannot be read.
    param([string]$LogName)
    try {
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($LogName)
        try {
            $record = $reader.ReadEvent()
            if ($null -ne $record) {
                $time = $record.TimeCreated
                $record.Dispose()
                return $time
            }
        } finally {
            $reader.Dispose()
        }
    } catch {
        return $null
    }
    $null
}

function Get-WhenFull {
    param($Log)
    switch ("$($Log.LogMode)") {
        'Circular' { 'overwrites the oldest events' }
        'AutoBackup' { 'archives the log and starts a new one' }
        'Retain' { 'stops logging new events' }
        default { "$($Log.LogMode)" }
    }
}

function Get-PercentFull {
    param($Log)
    if (-not $Log.MaximumSizeInBytes -or $Log.MaximumSizeInBytes -le 0) { return 0 }
    [math]::Min(100, [math]::Round(100 * [double]$Log.FileSize / $Log.MaximumSizeInBytes))
}

$problems = $null
$all = @(Get-WinEvent -ListLog * -ErrorAction SilentlyContinue -ErrorVariable problems)
if ($all.Count -eq 0) {
    Write-Output 'Result: the event logs could not be listed.'
    exit 1
}

$main = 'System', 'Application', 'Security'
$now = Get-Date
$summary = @()
$warnings = @()
$mainRows = @()
foreach ($name in $main) {
    $log = @($all | Where-Object { $_.LogName -eq $name }) | Select-Object -First 1
    if ($null -eq $log) {
        $mainRows += [pscustomobject]@{ Log = $name; 'Size MB' = ''; 'Limit MB' = ''; 'Full %' = ''; 'When full' = 'this log could not be read'; Records = ''; 'Oldest event' = ''; Covers = '' }
        continue
    }
    $oldest = Get-OldestTime $name
    $oldestText = 'none'
    $covers = ''
    if ($null -ne $oldest) {
        $oldestText = $oldest.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
        $span = $now - $oldest
        if ($span.TotalMinutes -lt 120) {
            $covers = '{0} minutes' -f [math]::Max(0, [math]::Round($span.TotalMinutes))
        } elseif ($span.TotalHours -lt 48) {
            $covers = '{0} hours' -f [math]::Round($span.TotalHours)
        } else {
            $covers = '{0} days' -f [math]::Round($span.TotalDays)
        }
    }
    $sizeMb = [math]::Round([double]$log.FileSize / 1MB, 1)
    $limitMb = [math]::Round([double]$log.MaximumSizeInBytes / 1MB, 1)
    $percent = Get-PercentFull $log
    $mainRows += [pscustomobject]@{
        Log            = $name
        'Size MB'      = $sizeMb
        'Limit MB'     = $limitMb
        'Full %'       = $percent
        'When full'    = Get-WhenFull $log
        Records        = $log.RecordCount
        'Oldest event' = $oldestText
        Covers         = $covers
    }
    $part = '{0} {1} of {2} MB' -f $name, $sizeMb, $limitMb
    if ($covers -ne '') { $part += ' (covers {0})' -f $covers }
    $summary += $part
    if (-not $log.IsEnabled) { $warnings += 'the {0} log is turned off' -f $name }
    if ("$($log.LogMode)" -eq 'Retain' -and $percent -ge 90) { $warnings += 'the {0} log does not overwrite old events and is {1}% full: when it is full, new events are lost' -f $name, $percent }
}

Write-Output '== Main logs =='
Write-Table $mainRows
Write-Output '"Covers" is how far back the log reaches now: a log that is full and overwrites keeps about that much history.'
Write-Output ''

$others = @($all | Where-Object { $main -notcontains $_.LogName -and $_.FileSize -gt 0 } | Sort-Object -Property FileSize -Descending)
Write-Output ('== Largest other logs (at most {0}) ==' -f $maxOthers)
if ($others.Count -eq 0) {
    Write-Output 'None.'
} else {
    $otherRows = @($others | Select-Object -First $maxOthers | ForEach-Object {
        [pscustomobject]@{
            Log         = $_.LogName
            'Size MB'   = [math]::Round([double]$_.FileSize / 1MB, 1)
            'Limit MB'  = [math]::Round([double]$_.MaximumSizeInBytes / 1MB, 1)
            'Full %'    = Get-PercentFull $_
            'When full' = Get-WhenFull $_
            Records     = $_.RecordCount
        }
    })
    Write-Table $otherRows
    if ($others.Count -gt $maxOthers) {
        $rest = @($others | Select-Object -Skip $maxOthers)
        Write-Output ('... and {0} smaller logs with {1} MB together.' -f $rest.Count, [math]::Round(($rest | Measure-Object -Property FileSize -Sum).Sum / 1MB, 1))
    }
}
Write-Output ''

$totalMb = [math]::Round(($all | Where-Object { $_.FileSize -gt 0 } | Measure-Object -Property FileSize -Sum).Sum / 1MB, 1)
Write-Output ('All event logs together: {0} MB in {1} logs.' -f $totalMb, @($all | Where-Object { $_.FileSize -gt 0 }).Count)
if (@($problems).Count -gt 0) { Write-Output ('{0} logs could not be read and are not counted.' -f @($problems).Count) }

# A log set to archive itself leaves one file behind each time it fills up, for good.
$folder = Join-Path $env:SystemRoot 'System32\winevt\Logs'
$archives = @(Get-ChildItem -LiteralPath $folder -Filter 'Archive-*.evtx' -File -ErrorAction SilentlyContinue)
if ($archives.Count -gt 0) {
    $archiveMb = [math]::Round(($archives | Measure-Object -Property Length -Sum).Sum / 1MB, 1)
    Write-Output ('Archived logs in {0}: {1} files, {2} MB.' -f $folder, $archives.Count, $archiveMb)
    if ($archiveMb -ge 1024) { $warnings += 'archived logs take {0} MB in {1}' -f $archiveMb, $folder }
}
Write-Output ''

$summary += 'all event logs together {0} MB' -f $totalMb
$result = 'Result: ' + ($summary -join '; ') + '.'
if ($warnings.Count -gt 0) { $result += ' ATTENTION: ' + ($warnings -join '; ') + '.' }
Write-Output $result
exit 0
