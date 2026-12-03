<#
.SYNOPSIS
Sums up the print service's errors and warnings of the last days from the event log, by event and printer.

.DESCRIPTION
EasyRMM built-in script win.printing.print-errors. Read-only.
It reads the print service's Admin log (Microsoft-Windows-PrintService/Admin), where Windows records what goes wrong
with printing, and its Operational log when that is turned on.
Exit code 0: the errors and warnings were summed up, also when there are none or the log is turned off.
Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$since = (Get-Date).AddDays(-$Days)
$period = if ($Days -eq 1) { 'the last day' } else { 'the last {0} days' -f $Days }
$limit = 5000
$levels = @{ 1 = 'critical'; 2 = 'error'; 3 = 'warning' }

Write-Output '== Print service logs =='
$read = @()
$events = @()
$cut = $false
foreach ($name in 'Admin', 'Operational') {
    $logName = 'Microsoft-Windows-PrintService/' + $name
    $log = Get-WinEvent -ListLog $logName -ErrorAction SilentlyContinue
    if ($null -eq $log) {
        Write-Output ('{0}: this Windows does not have it.' -f $name)
        continue
    }
    if (-not $log.IsEnabled) {
        $default = if ($name -eq 'Operational') { ' (as Windows sets it up: it would record every document printed)' } else { '' }
        Write-Output ('{0}: turned off{1}.' -f $name, $default)
        continue
    }
    $read += $name
    # Levels 1 to 3 are critical, error and warning. Nothing found is an answer, not an error.
    $found = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; Level = 1, 2, 3; StartTime = $since } -MaxEvents ($limit + 1) -ErrorAction SilentlyContinue)
    if ($found.Count -gt $limit) {
        $cut = $true
        $found = @($found | Select-Object -First $limit)
    }
    $oldest = @(Get-WinEvent -LogName $logName -Oldest -MaxEvents 1 -ErrorAction SilentlyContinue)
    $reach = if ($oldest.Count -gt 0) { 'its oldest entry is from {0}' -f $oldest[0].TimeCreated.ToString('yyyy-MM-dd HH:mm') } else { 'it is empty' }
    Write-Output ('{0}: on; errors and warnings in {1}: {2}; {3}.' -f $name, $period, $found.Count, $reach)
    $events += $found
}
Write-Output ''

if ($read.Count -eq 0) {
    Write-Output 'Result: the print service''s logs are turned off or missing on this computer, so no print errors are being recorded.'
    exit 0
}
if ($events.Count -eq 0) {
    Write-Output ('Result: no print error or warning in {0}.' -f $period)
    exit 0
}

# Which printer an event is about is one of its values; which one differs by event. The values are compared with
# the names of the printers this computer has: that needs no knowledge of the event's text or language.
$printerNames = @()
if (Get-Command -Name Get-Printer -ErrorAction SilentlyContinue) {
    $printerNames = @(Get-Printer -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
}

$rows = @($events | ForEach-Object {
    $values = @($_.Properties | ForEach-Object { "$($_.Value)" })
    $printer = @($printerNames | Where-Object { $values -contains $_ } | Select-Object -First 1)
    $message = "$($_.Message)"
    if ($message -eq '') { $message = '(Windows has no text for this event)' }
    $message = ($message -split "\r?\n")[0].Trim()
    if ($message.Length -gt 110) { $message = $message.Substring(0, 107) + '...' }
    [pscustomobject]@{
        Id      = $_.Id
        Level   = $levels[[int]$_.Level]
        Printer = if ($printer.Count -gt 0) { $printer[0] } else { '-' }
        Time    = $_.TimeCreated
        Message = $message
    }
})

$groups = @($rows | Group-Object -Property Id, Printer | Sort-Object -Property Count -Descending)
Write-Output ('== Errors and warnings of {0}, by event and printer ==' -f $period)
$shown = 40
Write-Table ($groups | Select-Object -First $shown | ForEach-Object {
    $newest = $_.Group | Sort-Object -Property Time -Descending | Select-Object -First 1
    [pscustomobject]@{
        Count          = $_.Count
        Event          = $newest.Id
        Level          = $newest.Level
        Printer        = $newest.Printer
        Last           = $newest.Time.ToString('yyyy-MM-dd HH:mm')
        'What it says' = $newest.Message
    }
})
if ($groups.Count -gt $shown) { Write-Output ('... and {0} more kinds, each rarer than those shown.' -f ($groups.Count - $shown)) }
if ($cut) { Write-Output ('Only the newest {0} events of a log were read: there are more in {1}.' -f $limit, $period) }
Write-Output 'Printer "-": the event names no printer that this computer has now.'
Write-Output ''

$top = $groups[0]
$topRow = $top.Group[0]
$errors = @($rows | Where-Object { $_.Level -ne 'warning' }).Count
$on = if ($topRow.Printer -ne '-') { ' on ' + $topRow.Printer } else { '' }
Write-Output ('Result: print errors in {0}: {1}, warnings: {2}; the most frequent is event {3}{4}: {5} of them.' -f $period, $errors, ($rows.Count - $errors), $topRow.Id, $on, $top.Count)
exit 0
