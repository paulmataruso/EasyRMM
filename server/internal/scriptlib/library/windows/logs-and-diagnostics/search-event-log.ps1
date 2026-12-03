<#
.SYNOPSIS
Searches one event log for the events of the last hours that match an event ID, a source, a level or a text.

.DESCRIPTION
EasyRMM built-in script win.logs.search. Read-only.
Exit code 0: the log was searched (also when nothing matched). Exit code 1: the log does not exist or cannot be
read, or an argument was not understood.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$LogName = 'System',

    [ValidateRange(1, 8760)]
    [int]$Hours = 24,

    [string]$EventId,

    [string]$Provider,

    [ValidateSet('Critical', 'Error', 'Warning', 'Information')]
    [string]$Level,

    [string]$Contains,

    [ValidateRange(1, 500)]
    [int]$Top = 50
)

$ErrorActionPreference = 'Stop'

# The most events looked at, and the longest the search goes on. A text search formats each event's message,
# which is slow, so it looks at fewer.
$scanCap = 10000
$scanCapText = 5000
$maxSeconds = 120
$maxIds = 20
$width = 120

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Message {
    # The event's message, or what the event carries when no message text is registered for it.
    param($Record)
    $text = $null
    try { $text = $Record.FormatDescription() } catch { $text = $null }
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = @($Record.Properties | ForEach-Object { $_.Value } | Where-Object { $_ -is [string] -or $_ -is [ValueType] }) -join ' | '
    }
    "$text"
}

function Get-Start {
    # The start of a message on one line.
    param([string]$Text)
    $lines = @($Text -split "\r?\n" | ForEach-Object { ($_ -replace '\s+', ' ').Trim() } | Where-Object { $_ })
    $line = $lines -join ' '
    if ($line.Length -gt $width) { $line = $line.Substring(0, $width - 3) + '...' }
    $line
}

function Get-LevelName {
    param($Record)
    # The Security log's events have no level; they say whether what they record succeeded.
    $keywords = 0L
    if ($null -ne $Record.Keywords) { $keywords = [long]$Record.Keywords }
    if (($keywords -band 0x0010000000000000L) -ne 0) { return 'Audit failure' }
    if (($keywords -band 0x0020000000000000L) -ne 0) { return 'Audit success' }
    switch ([int]$Record.Level) {
        1 { 'Critical' }
        2 { 'Error' }
        3 { 'Warning' }
        5 { 'Verbose' }
        default { 'Information' }
    }
}

function Stop-WithProblem {
    param([string]$Text)
    Write-Output ('Result: ' + $Text)
    exit 1
}

# The log, by the name Windows knows it under.
$wanted = "$LogName".Trim()
if ($wanted -eq '' -or $wanted.Length -gt 256 -or $wanted -match '[\x00-\x1f]') {
    Stop-WithProblem '-LogName must be the name of an event log, such as System, Application or Security.'
}
$session = [System.Diagnostics.Eventing.Reader.EventLogSession]::GlobalSession
$allLogs = @($session.GetLogNames() | Sort-Object)
$log = @($allLogs | Where-Object { $_ -eq $wanted }) | Select-Object -First 1
if (-not $log) {
    $similar = @($allLogs | Where-Object { $_.IndexOf($wanted, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($similar.Count -eq 0) {
        Write-Output ('No event log has a name that contains "{0}". The main logs are System, Application, Security and Setup.' -f $wanted)
    } else {
        Write-Output ('Event logs whose name contains "{0}":' -f $wanted)
        $similar | Select-Object -First 40 | ForEach-Object { Write-Output ('  ' + $_) }
        if ($similar.Count -gt 40) { Write-Output ('  ... and {0} more.' -f ($similar.Count - 40)) }
    }
    Write-Output ''
    Stop-WithProblem ('this computer has no event log named "{0}".' -f $wanted)
}

# The event IDs: numbers separated by commas.
$ids = @()
if ("$EventId".Trim() -ne '') {
    foreach ($part in "$EventId".Split(',')) {
        $number = 0
        if ($part.Trim() -notmatch '^\d{1,5}$' -or -not [int]::TryParse($part.Trim(), [ref]$number) -or $number -gt 65535) {
            Stop-WithProblem ('-EventId must be numbers from 0 to 65535 separated by commas, such as 7000,7009; "{0}" is not.' -f $EventId)
        }
        if ($ids -notcontains $number) { $ids += $number }
    }
    if ($ids.Count -gt $maxIds) { Stop-WithProblem ('-EventId takes at most {0} numbers.' -f $maxIds) }
}

# The source. Its name goes into the query as text between quotes, so it must have none of its own.
$source = "$Provider".Trim()
$sourceNote = ''
if ($source -ne '') {
    if ($source.Length -gt 200 -or $source -match '[\x00-\x1f''"<>&]') {
        Stop-WithProblem '-Provider must be the name of an event source, such as Service Control Manager, without quotes.'
    }
    $registered = @()
    try { $registered = @((New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration($log)).ProviderNames) } catch { $registered = @() }
    $exact = @($registered | Where-Object { $_ -eq $source -and $_ -notmatch '[''"]' }) | Select-Object -First 1
    if ($exact) {
        $source = $exact
    } else {
        $sourceNote = 'No source of that name writes to this log now; events of that exact name are searched for all the same.'
        $near = @($registered | Where-Object { $_.IndexOf($source, [StringComparison]::OrdinalIgnoreCase) -ge 0 } | Sort-Object | Select-Object -First 10)
        if ($near.Count -gt 0) { $sourceNote += ' Sources with a similar name: ' + ($near -join ', ') + '.' }
    }
}

$text = "$Contains"
if ($text.Length -gt 200) { Stop-WithProblem '-Contains takes at most 200 characters.' }

$since = (Get-Date).AddHours(-$Hours)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
$conditions = @("TimeCreated[@SystemTime>='$sinceUtc']")
if ($ids.Count -gt 0) { $conditions += '(' + (($ids | ForEach-Object { 'EventID={0}' -f $_ }) -join ' or ') + ')' }
if ($source -ne '') { $conditions += "Provider[@Name='$source']" }
switch ($Level) {
    'Critical' { $conditions += 'Level=1' }
    'Error' { $conditions += 'Level=2' }
    'Warning' { $conditions += 'Level=3' }
    # Events written without a level count as information, as the Event Viewer shows them.
    'Information' { $conditions += '(Level=4 or Level=0)' }
}
$xpath = '*[System[' + ($conditions -join ' and ') + ']]'

Write-Output ('== {0} log, last {1} hours ==' -f $log, $Hours)
$asked = @()
if ($ids.Count -gt 0) { $asked += 'event ID ' + ($ids -join ', ') }
if ($source -ne '') { $asked += 'source ' + $source }
if ($Level) { $asked += 'level ' + $Level }
if ($text -ne '') { $asked += 'text "{0}"' -f $text }
if ($asked.Count -gt 0) { Write-Output ('Searched for: ' + ($asked -join '; ')) }
if ($sourceNote -ne '') { Write-Output $sourceNote }

$limit = $scanCap
if ($text -ne '') { $limit = $scanCapText }
$rows = New-Object System.Collections.Generic.List[object]
$scanned = 0
$matched = 0
# Set when the search stopped before the end of the period: why, and the time of the oldest event it looked at.
$more = $false
$stopped = ''
$oldest = $null
$deadline = (Get-Date).AddSeconds($maxSeconds)
try {
    $query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($log, [System.Diagnostics.Eventing.Reader.PathType]::LogName, $xpath)
    $query.ReverseDirection = $true
    $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
    try {
        while ($true) {
            if ($scanned -ge $limit) { $more = $true; $stopped = 'after {0} events' -f $scanned; break }
            if ((Get-Date) -gt $deadline) { $more = $true; $stopped = 'after {0} seconds' -f $maxSeconds; break }
            $record = $reader.ReadEvent()
            if ($null -eq $record) { break }
            $scanned++
            $oldest = $record.TimeCreated
            $message = $null
            if ($text -ne '') {
                $message = Get-Message $record
                if ($message.IndexOf($text, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $record.Dispose(); continue }
                # Enough to list: the rest is not read, since each one costs a message to format.
                if ($rows.Count -ge $Top) { $more = $true; $record.Dispose(); break }
            }
            $matched++
            if ($rows.Count -lt $Top) {
                if ($null -eq $message) { $message = Get-Message $record }
                $rows.Add([pscustomobject]@{
                    Time    = $record.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
                    Level   = Get-LevelName $record
                    Source  = $record.ProviderName
                    ID      = $record.Id
                    Message = Get-Start $message
                })
            }
            $record.Dispose()
        }
    } finally {
        $reader.Dispose()
    }
} catch {
    $cause = $_.Exception
    while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
    Write-Output ''
    Stop-WithProblem ('the {0} log could not be read: {1}' -f $log, ("$($cause.Message)" -replace '\s+', ' ').Trim())
}

Write-Output ''
# Where the search stopped early, events older than this were not looked at.
$reach = ''
if ($stopped -ne '' -and $null -ne $oldest) {
    $reach = ' The search stopped {0}: events from before {1} were not looked at.' -f $stopped, $oldest.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
}
if ($rows.Count -eq 0) {
    Write-Output ('Result: no matching event in the {0} log in the last {1} hours.{2}' -f $log, $Hours, $reach)
    exit 0
}
Write-Table $rows
Write-Output ''
if ($text -ne '') {
    $result = 'Result: the newest {0} matching events of the {1} log in the last {2} hours are listed' -f $rows.Count, $log, $Hours
    if ($more -and $stopped -eq '') {
        $result += '; there may be more (raise -Top).'
    } elseif ($more) {
        $result += '.' + $reach
    } else {
        $result += '; there are no more.'
    }
} else {
    $count = "$matched"
    if ($more) { $count = 'more than {0}' -f $matched }
    $result = 'Result: {0} matching events in the {1} log in the last {2} hours; the newest {3} are listed.' -f $count, $log, $Hours, $rows.Count
}
Write-Output $result
exit 0
