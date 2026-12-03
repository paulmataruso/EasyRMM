<#
.SYNOPSIS
Lists the services that did not start, timed out, stopped unexpectedly or failed in the last days, with what happened in plain words.

.DESCRIPTION
EasyRMM built-in script win.logs.service-failures. Read-only.
Exit code 0 always, unless the System log cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'

# The most events read, and the most rows listed.
$cap = 5000
$maxRows = 60

# The Service Control Manager's events about a service that failed. At: the position of the service's name among
# the event's values. Other: the position of a second name (a service it depends on, or its account).
# Error: the position of a Windows error code. Own: the position of an error code of the service's own.
# Nth: the position of the number of failures in a row. Wait: the position of the time waited, in milliseconds.
$known = @{
    7000 = @{ At = 0; Error = 1; What = 'did not start' }
    7001 = @{ At = 0; Other = 1; Error = 2; What = 'did not start: a service it depends on failed' }
    7003 = @{ At = 0; Other = 1; What = 'did not start: a service it depends on is missing' }
    7009 = @{ At = 1; Wait = 0; What = 'did not answer in time when it was started' }
    7011 = @{ At = 1; Wait = 0; What = 'did not answer a request in time' }
    7022 = @{ At = 0; What = 'hung while starting' }
    7023 = @{ At = 0; Error = 1; What = 'stopped with an error' }
    7024 = @{ At = 0; Own = 1; What = 'stopped with an error of its own' }
    7031 = @{ At = 0; Nth = 1; What = 'stopped unexpectedly; Windows took the recovery action' }
    7032 = @{ At = 1; Error = 2; What = 'stopped unexpectedly, and the recovery action failed' }
    7034 = @{ At = 0; Nth = 1; What = 'stopped unexpectedly' }
    7038 = @{ At = 0; Other = 1; Error = 2; What = 'could not sign in with its account' }
    7041 = @{ At = 0; Other = 1; What = 'its account may not sign in as a service' }
}

# What the Windows error codes seen most often with services mean.
$errors = @{
    2    = 'file not found'
    3    = 'path not found'
    5    = 'access denied'
    21   = 'the device is not ready'
    50   = 'the request is not supported'
    193  = 'not a valid program'
    1053 = 'did not answer the start request in time'
    1058 = 'disabled, or has no enabled device'
    1067 = 'its process ended unexpectedly'
    1068 = 'a service it depends on did not start'
    1069 = 'sign-in failed'
    1075 = 'a service it depends on does not exist'
    1079 = 'its account differs from that of the other services in its process'
    1115 = 'the computer was shutting down'
    1326 = 'user name or password is wrong'
    1330 = 'the password has expired'
    1331 = 'the account is disabled'
    1385 = 'the account may not sign in this way'
    1450 = 'not enough system resources'
    1455 = 'the paging file is too small'
    1909 = 'the account is locked out'
}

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
    # The event's value at a position, as text; '' when there is none or it is not text or a number.
    param($Values, $Index)
    if ($null -eq $Index -or $Values.Count -le $Index) { return '' }
    $value = $Values[$Index]
    if ($value -is [string] -or $value -is [ValueType]) { return "$value".Trim() }
    ''
}

function Format-ErrorCode {
    # The event carries an error as "%%1053": a reference to the error's text in the computer's language.
    param([string]$Raw)
    if ($Raw -notmatch '^%%(-?\d+)$') { return $Raw }
    $number = [long]$Matches[1]
    if ($number -lt 0) { $number += 4294967296 }
    # 0x8007nnnn is the Windows error nnnn in another form.
    if (($number -band 0xFFFF0000L) -eq 0x80070000L) { $number = $number -band 0xFFFF }
    if ($number -gt 65535) { return 'error 0x{0:X8}' -f $number }
    if ($errors.ContainsKey([int]$number)) { return 'error {0}: {1}' -f $number, $errors[[int]$number] }
    'error {0}' -f $number
}

# The services of this computer, by name and by display name: an event names a service by either. The service
# manager is asked, not WMI, which may not answer on the very computer this script is run on to find out why.
$byName = @{}
$byDisplay = @{}
foreach ($service in @(Get-Service -ErrorAction SilentlyContinue)) {
    $byName[$service.Name] = $service
    if ($service.DisplayName) { $byDisplay[$service.DisplayName] = $service }
}

$since = (Get-Date).AddDays(-$Days)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
$idQuery = (@($known.Keys | Sort-Object) | ForEach-Object { 'EventID={0}' -f $_ }) -join ' or '
$xpath = "*[System[Provider[@Name='Service Control Manager'] and ($idQuery) and TimeCreated[@SystemTime>='$sinceUtc']]]"
$records = @(Read-EventLog -LogName 'System' -XPath $xpath -Max $cap)

$groups = [ordered]@{}
foreach ($record in $records) {
    $id = [int]$record.Id
    $time = $record.TimeCreated
    $values = @($record.Properties | ForEach-Object { $_.Value })
    $record.Dispose()
    $entry = $known[$id]
    if ($null -eq $entry) { continue }

    # Most of these events carry the service's short name as their last value, in bytes; all carry a name as text.
    $named = Get-Value $values $entry.At
    $short = ''
    if ($values.Count -gt 0 -and $values[$values.Count - 1] -is [byte[]]) {
        $short = [Text.Encoding]::Unicode.GetString($values[$values.Count - 1]).Trim([char]0).Trim()
    }
    $service = $null
    if ($short -ne '' -and $byName.ContainsKey($short)) {
        $service = $byName[$short]
    } elseif ($named -ne '' -and $byDisplay.ContainsKey($named)) {
        $service = $byDisplay[$named]
    } elseif ($named -ne '' -and $byName.ContainsKey($named)) {
        $service = $byName[$named]
    }
    $down = $false
    if ($null -ne $service) {
        $label = '{0} ({1})' -f $service.DisplayName, $service.Name
        $now = "$($service.Status)".ToLowerInvariant()
        # A service that starts on demand, or on a trigger, is stopped most of the time; one that starts
        # automatically should run.
        if ("$($service.StartType)" -eq 'Automatic' -and "$($service.Status)" -ne 'Running') {
            $down = -not (Test-Path -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}\TriggerInfo' -f $service.Name))
        }
    } else {
        $label = $named
        if ($label -eq '') { $label = $short }
        if ($label -eq '') { $label = '(not named)' }
        $now = 'not installed now'
    }

    $key = ('{0}|{1}' -f $label, $id).ToLowerInvariant()
    if ($groups.Contains($key)) {
        $groups[$key].Count++
        continue
    }
    # The records come newest first, so this one is the group's latest: its details are the ones shown.
    $details = @()
    $other = Get-Value $values $entry.Other
    if ($other -ne '') { $details += $other }
    $code = Get-Value $values $entry.Error
    if ($code -ne '') { $details += Format-ErrorCode $code }
    $own = Get-Value $values $entry.Own
    if ($own -ne '') { $details += 'its own error ' + ($own -replace '^%%', '') }
    $times = Get-Value $values $entry.Nth
    if ($times -ne '') { $details += 'failure number {0} in a row' -f $times }
    $wait = Get-Value $values $entry.Wait
    if ($wait -ne '') { $details += 'waited {0} ms' -f $wait }
    $groups[$key] = [pscustomobject]@{ Service = $label; Now = $now; Down = $down; Id = $id; What = $entry.What; Count = 1; Last = $time; Detail = ($details -join '; ') }
}

Write-Output ('== Service failures in the last {0} days ==' -f $Days)
if ($groups.Count -eq 0) {
    Write-Output 'None.'
    Write-Output ''
    Write-Output ('Result: no service failed in the last {0} days.' -f $Days)
    exit 0
}

$sorted = @($groups.Values | Sort-Object -Property Service, @{ Expression = 'Last'; Descending = $true })
$rows = @($sorted | Select-Object -First $maxRows | ForEach-Object {
    [pscustomobject]@{
        Service         = $_.Service
        'What happened' = $_.What
        Event           = $_.Id
        Count           = $_.Count
        Last            = Format-When $_.Last
        Now             = $_.Now
        'Latest detail' = $_.Detail
    }
})
Write-Table $rows
if ($sorted.Count -gt $rows.Count) { Write-Output ('... and {0} more rows.' -f ($sorted.Count - $rows.Count)) }
if ($records.Count -ge $cap) { Write-Output ('Only the newest {0} events were read: older ones in the period are not counted.' -f $cap) }
Write-Output ''

# Per service, over all its kinds of failure.
$perService = @($sorted | Group-Object -Property Service | ForEach-Object {
    [pscustomobject]@{ Service = $_.Name; Count = ($_.Group | Measure-Object -Property Count -Sum).Sum; Down = $_.Group[0].Down }
} | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, Service)
$total = ($perService | Measure-Object -Property Count -Sum).Sum
$notRunning = @($perService | Where-Object { $_.Down })
$result = 'Result: {0} failure events of {1} services in the last {2} days; most often: {3} ({4}).' -f $total, $perService.Count, $Days, $perService[0].Service, $perService[0].Count
if ($notRunning.Count -gt 0) {
    $result += ' Set to start automatically and not running now: {0}.' -f (($notRunning | Select-Object -First 5 | ForEach-Object { $_.Service }) -join ', ')
}
if ($records.Count -ge $cap) { $result += ' The limit of {0} events was reached, so there are more.' -f $cap }
Write-Output $result
exit 0
