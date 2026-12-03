<#
.SYNOPSIS
Lists the programs that crashed or stopped responding in the last days, grouped by program and faulting module.

.DESCRIPTION
EasyRMM built-in script win.logs.application-crashes. Read-only.
Exit code 0 always, unless the Application log cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'

# The most events read, and the most rows listed in each table.
$cap = 5000
$maxRows = 30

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

function Get-Value {
    # The event's value at a position, as text; '' when the event has fewer values.
    param($Record, [int]$Index)
    if ($Record.Properties.Count -gt $Index) { return "$($Record.Properties[$Index].Value)".Trim() }
    ''
}

# What the exception codes seen most often mean.
$codes = @{
    'c0000005' = 'access violation'
    'c0000006' = 'could not read from disk or network'
    'c000001d' = 'illegal instruction'
    'c0000094' = 'division by zero'
    'c00000fd' = 'stack overflow'
    'c0000135' = 'a DLL was not found'
    'c0000142' = 'a DLL failed to start'
    'c0000374' = 'heap corruption'
    'c0000409' = 'stack buffer overrun or fail fast'
    'c000041d' = 'error in a callback'
    'c0000417' = 'invalid parameter to a C runtime function'
    '80000003' = 'breakpoint'
    'e0434352' = '.NET exception'
    'e06d7363' = 'C++ exception'
    '40000015' = 'the program ended itself (abort)'
}

function Format-Code {
    param([string]$Code)
    $plain = ($Code -replace '^0x', '').ToLowerInvariant()
    if ($plain -eq '') { return '' }
    if ($codes.ContainsKey($plain)) { return '0x{0} ({1})' -f $plain, $codes[$plain] }
    '0x' + $plain
}

function Group-Rows {
    # Groups the items by their key, the most frequent first. Items come newest first, so the first is the latest.
    param($Items)
    $groups = [ordered]@{}
    foreach ($item in $Items) {
        if ($groups.Contains($item.Key)) { $groups[$item.Key].Count++ } else { $groups[$item.Key] = [pscustomobject]@{ Count = 1; Latest = $item } }
    }
    @($groups.Values | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = { $_.Latest.Time }; Descending = $true })
}

function Write-Capped {
    param($Rows)
    Write-Table @($Rows | Select-Object -First $maxRows)
    if ($Rows.Count -gt $maxRows) { Write-Output ('... and {0} more rows.' -f ($Rows.Count - $maxRows)) }
}

$since = (Get-Date).AddDays(-$Days)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
# Application Error 1000: a program crashed. Application Hang 1002: a program stopped responding and was closed.
# .NET Runtime 1026: a .NET program ended on an exception nothing handled.
$sources = "Provider[@Name='Application Error' or @Name='Application Hang' or @Name='.NET Runtime']"
$xpath = "*[System[$sources and (EventID=1000 or EventID=1002 or EventID=1026) and TimeCreated[@SystemTime>='$sinceUtc']]]"
$records = @(Read-EventLog -LogName 'Application' -XPath $xpath -Max $cap)

$crashes = @()
$hangs = @()
$dotnet = @()
foreach ($record in $records) {
    $source = $record.ProviderName
    if ($source -eq 'Application Error' -and $record.Id -eq 1000) {
        $program = Get-Value $record 0
        $module = Get-Value $record 3
        $crashes += [pscustomobject]@{
            Key = ('{0}|{1}' -f $program, $module).ToLowerInvariant(); Time = $record.TimeCreated; Program = $program; Version = Get-Value $record 1
            Module = $module; ModuleVersion = Get-Value $record 4; Code = Get-Value $record 6; Path = Get-Value $record 10
        }
    } elseif ($source -eq 'Application Hang' -and $record.Id -eq 1002) {
        $program = Get-Value $record 0
        $hangs += [pscustomobject]@{ Key = $program.ToLowerInvariant(); Time = $record.TimeCreated; Program = $program; Version = Get-Value $record 1; Path = Get-Value $record 5 }
    } elseif ($source -eq '.NET Runtime' -and $record.Id -eq 1026) {
        # One text: "Application: name.exe", the runtime's version, and the exception with where it was thrown.
        # The names of programs and exception types are the same in every language; the words around them are not.
        $text = Get-Value $record 0
        $program = '(unknown)'
        if ($text -match '(?m)^[^:\r\n]+:\s*(\S[^\r\n]*?)\s*$') { $program = $Matches[1] }
        $exception = '(unknown)'
        if ($text -cmatch '\b((?:[A-Za-z_][A-Za-z0-9_]*\.)+[A-Za-z_][A-Za-z0-9_]*(?:Exception|Error))\b') { $exception = $Matches[1] }
        $dotnet += [pscustomobject]@{ Key = ('{0}|{1}' -f $program, $exception).ToLowerInvariant(); Time = $record.TimeCreated; Program = $program; Exception = $exception }
    }
    $record.Dispose()
}

Write-Output ('== Crashes in the last {0} days ==' -f $Days)
if ($crashes.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @(Group-Rows $crashes | ForEach-Object {
        [pscustomobject]@{
            Count             = $_.Count
            Last              = Format-When $_.Latest.Time
            Program           = $_.Latest.Program
            Version           = $_.Latest.Version
            'Faulting module' = $_.Latest.Module
            'Module version'  = $_.Latest.ModuleVersion
            'Exception code'  = Format-Code $_.Latest.Code
        }
    })
    Write-Capped $rows
}
Write-Output ''

Write-Output ('== Programs that stopped responding in the last {0} days ==' -f $Days)
if ($hangs.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @(Group-Rows $hangs | ForEach-Object {
        [pscustomobject]@{ Count = $_.Count; Last = Format-When $_.Latest.Time; Program = $_.Latest.Program; Version = $_.Latest.Version; Path = $_.Latest.Path }
    })
    Write-Capped $rows
}
Write-Output ''

Write-Output ('== .NET programs ended by an unhandled exception in the last {0} days ==' -f $Days)
if ($dotnet.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @(Group-Rows $dotnet | ForEach-Object {
        [pscustomobject]@{ Count = $_.Count; Last = Format-When $_.Latest.Time; Program = $_.Latest.Program; Exception = $_.Latest.Exception }
    })
    Write-Capped $rows
    Write-Output 'Windows usually logs such an end as a crash too, so the same event may be counted in both tables.'
}
Write-Output ''

if ($records.Count -ge $cap) {
    Write-Output ('Only the newest {0} events were read: older ones in the period are not counted.' -f $cap)
    Write-Output ''
}
if ($crashes.Count + $hangs.Count + $dotnet.Count -eq 0) {
    Write-Output ('Result: no program crashed or stopped responding in the last {0} days.' -f $Days)
    exit 0
}
$worst = @(Group-Rows @($crashes + $hangs))
$result = 'Result: crashes: {0}, hangs: {1}, .NET unhandled exceptions: {2} in the last {3} days' -f $crashes.Count, $hangs.Count, $dotnet.Count, $Days
if ($worst.Count -gt 0) { $result += '; most often: {0} ({1})' -f $worst[0].Latest.Program, $worst[0].Count }
$result += '.'
if ($records.Count -ge $cap) { $result += ' The limit of {0} events was reached, so there are more.' -f $cap }
Write-Output $result
exit 0
