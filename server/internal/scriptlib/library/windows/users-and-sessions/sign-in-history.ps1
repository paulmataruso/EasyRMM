<#
.SYNOPSIS
Lists sign-ins, sign-outs, disconnects and reconnects of the last days, with the user and where each came from.

.DESCRIPTION
EasyRMM built-in script win.users.sign-in-history. Read-only.
It reads the session manager's own log (Microsoft-Windows-TerminalServices-LocalSessionManager/Operational), which
Windows keeps without any audit policy, for sign-ins at the computer itself and over Remote Desktop.
Exit code 0: the history was listed, also when there is none or the log is turned off.
Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7,

    [ValidateRange(1, 1000)]
    [int]$Top = 100
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$logName = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'
$log = Get-WinEvent -ListLog $logName -ErrorAction SilentlyContinue
if ($null -eq $log) {
    Write-Output 'Result: this Windows does not have the session manager''s log, so there is no sign-in history to show.'
    exit 0
}
if (-not $log.IsEnabled) {
    Write-Output 'Result: the session manager''s log is turned off on this computer, so no sign-in history is being kept.'
    exit 0
}

# The events are matched by number, never by their text, which is in the computer's language.
$what = @{ 21 = 'signed in'; 23 = 'signed out'; 24 = 'disconnected'; 25 = 'reconnected' }
$since = (Get-Date).AddDays(-$Days)
# One more than is shown, to know whether there are more. Nothing found is an answer, not an error.
$events = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; Id = @($what.Keys); StartTime = $since } -MaxEvents ($Top + 1) -ErrorAction SilentlyContinue)
$oldest = @(Get-WinEvent -LogName $logName -Oldest -MaxEvents 1 -ErrorAction SilentlyContinue)
$reach = 'The log is empty.'
if ($oldest.Count -gt 0) { $reach = 'The log''s oldest entry is from {0}.' -f $oldest[0].TimeCreated.ToString('yyyy-MM-dd HH:mm') }

$period = if ($Days -eq 1) { 'the last day' } else { 'the last {0} days' -f $Days }
Write-Output ('== Sign-ins and sign-outs of {0}, newest first ==' -f $period)
if ($events.Count -eq 0) {
    Write-Output 'None.'
    Write-Output $reach
    Write-Output ''
    Write-Output ('Result: nobody signed in or out in {0}, as far as the log goes. {1}' -f $period, $reach)
    exit 0
}

$more = $events.Count -gt $Top
$rows = @($events | Select-Object -First $Top | ForEach-Object {
    $data = ([xml]$_.ToXml()).Event.UserData.EventXML
    $address = "$($data.Address)"
    # The sign-out event carries no address. LOCAL is the computer's own screen and keyboard.
    $from = '-'
    if ($address -eq 'LOCAL') { $from = 'this computer' } elseif ($address -ne '') { $from = $address }
    [pscustomobject]@{
        Time    = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
        Event   = $what[[int]$_.Id]
        User    = "$($data.User)"
        Session = "$($data.SessionID)"
        From    = $from
    }
})
Write-Table $rows
if ($more) { Write-Output ('Only the newest {0} are shown: there are more in {1}. Ask for more with -Top, or fewer days.' -f $Top, $period) }
Write-Output $reach
Write-Output ''

Write-Output $(if ($more) { '== By user, of the events shown ==' } else { '== By user ==' })
$byUser = @($rows | Group-Object -Property User | Sort-Object -Property Name | ForEach-Object {
    $signIns = @($_.Group | Where-Object { $_.Event -eq 'signed in' })
    [pscustomobject]@{
        User           = $_.Name
        'Sign-ins'     = $signIns.Count
        'Last sign-in' = if ($signIns.Count -gt 0) { $signIns[0].Time.Substring(0, 16) } else { '-' }
        'From'         = if ($signIns.Count -gt 0) { $signIns[0].From } else { '-' }
        'Last event'   = '{0} {1}' -f $_.Group[0].Time.Substring(0, 16), $_.Group[0].Event
    }
})
Write-Table $byUser
Write-Output ''

$signIns = @($rows | Where-Object { $_.Event -eq 'signed in' })
$shown = if ($rows.Count -eq 1) { '1 session event' } else { '{0} session events' -f $rows.Count }
if ($more) { $shown = 'the newest ' + $shown }
if ($signIns.Count -gt 0) {
    $last = $signIns[0]
    Write-Output ('Result: {0} in {1}; the last sign-in was {2} from {3} at {4}.' -f $shown, $period, $last.User, $last.From, $last.Time.Substring(0, 16))
} else {
    Write-Output ('Result: {0} in {1}, none of them a sign-in.' -f $shown, $period)
}
exit 0
