<#
.SYNOPSIS
Lists how long the last start-ups of Windows took, in all and until the desktop, and whether Windows counted them as slow.

.DESCRIPTION
EasyRMM built-in script win.logs.boot-performance. Read-only.
Exit code 0 always: a computer on which Windows has recorded no start-up times is an answer, not a failure.
Windows' management service is asked once, for the time of the last start, and only for 20 seconds.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 50)]
    [int]$Top = 10
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Read-EventLog {
    # The newest events of a log that match an XPath query, newest first, without formatting their messages.
    # A log that does not exist gives nothing.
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

function Get-EventData {
    # The event's named values, by name.
    param($Record)
    $data = @{}
    $xml = [xml]$Record.ToXml()
    foreach ($node in $xml.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
        $name = $node.GetAttribute('Name')
        if ($name) { $data[$name] = $node.InnerText }
    }
    $data
}

function Get-Seconds {
    # A time in milliseconds, as whole seconds; nothing when the event does not have it.
    param($Data, [string]$Name)
    $value = 0L
    if ($Data.ContainsKey($Name) -and [long]::TryParse($Data[$Name], [ref]$value)) { return [math]::Round($value / 1000) }
    $null
}

# Event 100 of the performance diagnostics: one for each start-up Windows measured. Its level says whether
# Windows counted the start as slow: information is not, warning, error and critical are, each worse.
$log = 'Microsoft-Windows-Diagnostics-Performance/Operational'
$records = @(Read-EventLog -LogName $log -XPath '*[System[EventID=100]]' -Max $Top)

Write-Output '== Start-ups, the newest first =='
if ($records.Count -eq 0) {
    Write-Output 'None recorded.'
    Write-Output ''
    Write-Output 'Result: Windows has recorded no start-up times on this computer. It measures them on workstations; Windows Server usually records none.'
    exit 0
}

$starts = @()
foreach ($record in $records) {
    $data = Get-EventData $record
    $started = $record.TimeCreated
    if ($data.ContainsKey('BootStartTime')) {
        try { $started = [System.Xml.XmlConvert]::ToDateTime($data['BootStartTime'], [System.Xml.XmlDateTimeSerializationMode]::Local) } catch { $started = $record.TimeCreated }
    }
    $slow = switch ([int]$record.Level) {
        1 { 'yes (critical)' }
        2 { 'yes (error)' }
        3 { 'yes (warning)' }
        default { 'no' }
    }
    $starts += [pscustomobject]@{
        Started = $started
        Total   = Get-Seconds $data 'BootTime'
        Desktop = Get-Seconds $data 'MainPathBootTime'
        After   = Get-Seconds $data 'BootPostBootTime'
        Slow    = $slow
        Slower  = if ($data['BootIsDegradation'] -eq 'true') { 'yes' } else { 'no' }
        Update  = if ($data['BootIsRebootAfterInstall'] -eq 'true') { 'yes' } else { 'no' }
    }
    $record.Dispose()
}

$rows = @($starts | ForEach-Object {
    [pscustomobject]@{
        Started                 = Format-When $_.Started
        'Total s'               = $_.Total
        'To the desktop s'      = $_.Desktop
        'Settling after s'      = $_.After
        'Counted as slow'       = $_.Slow
        'Slower than usual'     = $_.Slower
        'After an installation' = $_.Update
    }
})
Write-Table $rows
Write-Output 'The total is the time to the desktop, which is what a person waits for, plus the time Windows needed to settle after it.'

# Windows does not measure every start-up: say so when the computer was started again after the newest one listed.
$last = $starts[0]
$unmeasured = ''
# The time of the last start is asked of Windows' management service on a second thread, and waited for only 20
# seconds: it is a side note, and the list above must be reported all the same.
$os = $null
$asking = [runspacefactory]::CreateRunspace()
$asking.Open()
$shell = [powershell]::Create()
$shell.Runspace = $asking
[void]$shell.AddCommand('Get-CimInstance').AddParameter('ClassName', 'Win32_OperatingSystem').AddParameter('ErrorAction', 'SilentlyContinue')
$pending = $shell.BeginInvoke()
if ($pending.AsyncWaitHandle.WaitOne(20000)) {
    try { $os = @($shell.EndInvoke($pending)) | Select-Object -First 1 } catch { $os = $null }
    $shell.Dispose()
}
if ($null -ne $os -and $null -ne $os.LastBootUpTime -and $os.LastBootUpTime -gt $last.Started.AddMinutes(10)) {
    $unmeasured = 'The computer was last started at {0}; Windows did not measure that start-up, usually because nobody signed in after it.' -f (Format-When $os.LastBootUpTime)
    Write-Output $unmeasured
}
Write-Output ''

$measured = @($starts | Where-Object { $null -ne $_.Total })
$result = 'Result: the last start-up that Windows measured ({0}) took {1} seconds, {2} of them to the desktop; Windows counted it as slow: {3}.' -f (Format-When $last.Started), $last.Total, $last.Desktop, $last.Slow
if ($measured.Count -gt 1) {
    $average = [math]::Round(($measured | Measure-Object -Property Total -Average).Average)
    $result += ' The average of the last {0} is {1} seconds.' -f $measured.Count, $average
}
if ($unmeasured -ne '') { $result += ' ' + $unmeasured }
Write-Output $result
exit 0
