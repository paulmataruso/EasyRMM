<#
.SYNOPSIS
Lists the starts, shutdowns and unexpected shutdowns of the last days, and who or what asked for each restart.

.DESCRIPTION
EasyRMM built-in script win.system.start-and-shutdown-history. Read-only.
Reads the System log by event number and by the events' own values, never by their text, so that it works the
same in every language. Newest first, at most 100 rows.
Exit code 0 always, unless the System log cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertTo-Ascii {
    param([string]$Text)
    ($Text -replace '[^\x20-\x7E]', '?').Trim()
}

function Get-LogEvent {
    param([string]$Provider, [int]$Id)
    @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = $Provider; Id = $Id; StartTime = $script:Since } -MaxEvents 100 -ErrorAction SilentlyContinue)
}

function Get-EventValue {
    param($LogEvent, [int]$Index)
    if ($LogEvent.Properties.Count -gt $Index) { "$($LogEvent.Properties[$Index].Value)" } else { '' }
}

# The log must be there: without it, "nothing found" would be a wrong answer.
$log = Get-WinEvent -ListLog 'System'
$script:Since = (Get-Date).AddDays(-$Days)
$rows = @()

# Event 27 of the boot loader: the computer came up. Its first value says how.
$kinds = @{ 0 = 'full start'; 1 = 'fast startup: Windows was resumed, not started afresh'; 2 = 'resumed from hibernation' }
foreach ($e in (Get-LogEvent 'Microsoft-Windows-Kernel-Boot' 27)) {
    $kind = [int]$e.Properties[0].Value
    $rows += [pscustomobject]@{ Time = $e.TimeCreated; Order = 3; What = 'Started'; Detail = if ($kinds.ContainsKey($kind)) { $kinds[$kind] } else { 'kind {0}' -f $kind } }
}

# Event 13 of the kernel: Windows shut down in good order.
foreach ($e in (Get-LogEvent 'Microsoft-Windows-Kernel-General' 13)) {
    $rows += [pscustomobject]@{ Time = $e.TimeCreated; Order = 2; What = 'Shut down'; Detail = 'in good order' }
}

# Event 1074: somebody or something asked for a shutdown or restart. Its values: the program, the computer, the
# reason in words, the reason's code, what was asked (in the computer's language), a comment, the account.
foreach ($e in (Get-LogEvent 'User32' 1074)) {
    $program = (Get-EventValue $e 0) -replace '\s*\([^()]*\)\s*$', ''
    $detail = '{0}, by {1} through {2} (reason code {3})' -f (Get-EventValue $e 4), (Get-EventValue $e 6), $program, (Get-EventValue $e 3)
    $comment = ConvertTo-Ascii (Get-EventValue $e 5)
    if ($comment.Length -gt 80) { $comment = $comment.Substring(0, 80) + ' ...' }
    if ($comment) { $detail += '; comment: ' + $comment }
    $rows += [pscustomobject]@{ Time = $e.TimeCreated; Order = 1; What = 'Requested'; Detail = ConvertTo-Ascii $detail }
}

# Event 6008, written at the next start: the shutdown before was not in good order. Its values are the time and
# the date Windows was last seen running, as text.
$unexpected = @(Get-LogEvent 'EventLog' 6008)
foreach ($e in $unexpected) {
    $last = ('{0} {1}' -f (Get-EventValue $e 1), (Get-EventValue $e 0)) -replace '[^\x20-\x7E]', ''
    $rows += [pscustomobject]@{ Time = $e.TimeCreated; Order = 5; What = 'Unexpected shutdown'; Detail = 'found at this start; Windows was last running at {0}' -f $last.Trim() }
}

# Event 41 of Kernel-Power, also written at the next start. Its first value is the stop error's code, 0 without one.
$unclean = @(Get-LogEvent 'Microsoft-Windows-Kernel-Power' 41)
foreach ($e in $unclean) {
    $stop = [long]$e.Properties[0].Value
    $detail = if ($stop -eq 0) { 'no stop error: the power was lost, the computer was reset, or it hung' } else { 'after stop error 0x{0:X8}' -f $stop }
    $rows += [pscustomobject]@{ Time = $e.TimeCreated; Order = 4; What = 'Not shut down properly'; Detail = $detail }
}

$rows = @($rows | Sort-Object -Property @{ Expression = 'Time'; Descending = $true }, @{ Expression = 'Order'; Descending = $true })
$span = if ($Days -eq 1) { 'day' } else { '{0} days' -f $Days }
Write-Output ('== Starts and shutdowns of the last {0}, newest first ==' -f $span)
if ($rows.Count -eq 0) {
    Write-Output 'None in the System log.'
} else {
    Write-Table ($rows | Select-Object -First 100 | ForEach-Object { [pscustomobject]@{ When = $_.Time.ToString('yyyy-MM-dd HH:mm:ss'); What = $_.What; Detail = $_.Detail } })
    if ($rows.Count -gt 100) { Write-Output 'Only the newest 100 rows are shown.' }
}
Write-Output ''

$oldest = Get-WinEvent -LogName 'System' -Oldest -MaxEvents 1 -ErrorAction SilentlyContinue
if ($null -ne $oldest -and $oldest.TimeCreated -gt $script:Since) {
    Write-Output ('The System log only reaches back to {0}: what happened before is not in it.' -f $oldest.TimeCreated.ToString('yyyy-MM-dd HH:mm'))
    Write-Output ''
}

$starts = @($rows | Where-Object { $_.What -eq 'Started' }).Count
$bad = [math]::Max($unexpected.Count, $unclean.Count)
$records = if ($log.RecordCount) { '' } else { ' The System log is empty.' }
Write-Output ('Result: in the last {2}, starts: {0}; unexpected shutdowns: {1}.{3}' -f $starts, $bad, $span, $records)
exit 0
