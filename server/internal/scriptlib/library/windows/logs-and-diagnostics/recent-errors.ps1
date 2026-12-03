<#
.SYNOPSIS
Lists the critical and error events of the System and Application logs of the last hours, grouped by source and event ID.

.DESCRIPTION
EasyRMM built-in script win.logs.recent-errors. Read-only.
Exit code 0 always, unless the event logs cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 720)]
    [int]$Hours = 24,

    [ValidateRange(1, 100)]
    [int]$Top = 25
)

$ErrorActionPreference = 'Stop'

# The most events read from one log. A log that floods is cut here, and the output says so.
$cap = 10000

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Read-EventLog {
    # The newest events of a log that match an XPath query, newest first. The messages are not formatted here:
    # that is the slow part of reading events, and only a few are shown. A log that does not exist gives nothing.
    param([string]$LogName, [string]$XPath, [int]$Max)
    $found = New-Object System.Collections.Generic.List[object]
    $query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($LogName, [System.Diagnostics.Eventing.Reader.PathType]::LogName, $XPath)
    $query.ReverseDirection = $true
    try {
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        if ($cause -is [System.Diagnostics.Eventing.Reader.EventLogNotFoundException]) { return $found }
        throw
    }
    try {
        while ($found.Count -lt $Max) {
            $record = $reader.ReadEvent()
            if ($null -eq $record) { break }
            $found.Add($record)
        }
    } finally {
        $reader.Dispose()
    }
    $found
}

function Get-FirstLine {
    # The first line of an event's message, or what the event carries when no message text is registered for it.
    param($Record, [int]$Width)
    $text = $null
    try { $text = $Record.FormatDescription() } catch { $text = $null }
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = @($Record.Properties | ForEach-Object { $_.Value } | Where-Object { $_ -is [string] -or $_ -is [ValueType] }) -join ' | '
    }
    $lines = @("$text" -split "\r?\n" | ForEach-Object { ($_ -replace '\s+', ' ').Trim() } | Where-Object { $_ })
    $line = ''
    if ($lines.Count -gt 0) { $line = $lines[0] }
    # "... failed with the following error:" has what matters on the next line.
    if ($lines.Count -gt 1 -and $line.EndsWith(':')) { $line = $line + ' ' + $lines[1] }
    if ($line.Length -gt $Width) { $line = $line.Substring(0, $Width - 3) + '...' }
    $line
}

$since = (Get-Date).AddHours(-$Hours)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
# Level 1 is critical, level 2 is error.
$xpath = "*[System[(Level=1 or Level=2) and TimeCreated[@SystemTime>='$sinceUtc']]]"

$totals = [ordered]@{}
$kinds = 0
$critical = 0
$capped = @()
$busiest = $null

foreach ($log in 'System', 'Application') {
    $records = @(Read-EventLog -LogName $log -XPath $xpath -Max $cap)
    $totals[$log] = $records.Count
    if ($records.Count -ge $cap) { $capped += $log }

    # The records come newest first, so the first one of a source and ID is its latest.
    $groups = @{}
    foreach ($record in $records) {
        $key = '{0}|{1}' -f $record.ProviderName, $record.Id
        if ($groups.ContainsKey($key)) {
            $groups[$key].Count++
            $record.Dispose()
        } else {
            $groups[$key] = [pscustomobject]@{ Source = $record.ProviderName; Id = $record.Id; Count = 1; Last = $record.TimeCreated; Level = $record.Level; Latest = $record }
        }
        if ($record.Level -eq 1) { $critical++ }
    }
    $sorted = @($groups.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Last'; Descending = $true })
    $kinds += $sorted.Count
    if ($sorted.Count -gt 0 -and ($null -eq $busiest -or $sorted[0].Count -gt $busiest.Count)) { $busiest = $sorted[0] }

    Write-Output ('== {0} log: critical and error events of the last {1} hours ==' -f $log, $Hours)
    if ($sorted.Count -eq 0) {
        Write-Output 'None.'
        Write-Output ''
        continue
    }
    $rows = @($sorted | Select-Object -First $Top | ForEach-Object {
        [pscustomobject]@{
            Count            = $_.Count
            Last             = Format-When $_.Last
            Level            = if ($_.Level -eq 1) { 'Critical' } else { 'Error' }
            Source           = $_.Source
            ID               = $_.Id
            'Latest message' = Get-FirstLine -Record $_.Latest -Width 110
        }
    })
    Write-Table $rows
    if ($sorted.Count -gt $rows.Count) {
        $rest = @($sorted | Select-Object -Skip $Top)
        Write-Output ('... and {0} more kinds with {1} events (raise -Top to see them).' -f $rest.Count, ($rest | Measure-Object -Property Count -Sum).Sum)
    }
    if ($capped -contains $log) {
        Write-Output ('Only the newest {0} events of this log were read: older ones in the period are not counted.' -f $cap)
    }
    Write-Output ''
}

$total = $totals['System'] + $totals['Application']
if ($total -eq 0) {
    Write-Output ('Result: no critical or error events in the System and Application logs in the last {0} hours.' -f $Hours)
    exit 0
}
$counts = 'System {0}, Application {1}; {2} critical' -f $totals['System'], $totals['Application'], $critical
$most = '{0} {1} ({2})' -f $busiest.Source, $busiest.Id, $busiest.Count
$result = 'Result: critical and error events in the last {0} hours: {1} ({2}), of {3} kinds; most often: {4}.' -f $Hours, $total, $counts, $kinds, $most
if ($capped.Count -gt 0) {
    $result += ' The limit of {0} events was reached in the {1} log, so there are more.' -f $cap, ($capped -join ' and the ')
}
Write-Output $result
exit 0
