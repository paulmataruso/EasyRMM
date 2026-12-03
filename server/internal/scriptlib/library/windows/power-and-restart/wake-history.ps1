<#
.SYNOPSIS
Shows what woke the computer from sleep, what is allowed to wake it, and its recent sleeps and wakes.

.DESCRIPTION
EasyRMM built-in script win.power.wake-history. Read-only.
It reads the System event log, the scheduled tasks and the devices themselves, not the text of powercfg, so it
works in every language of Windows.
Exit code 0 always, also on a computer that never sleeps, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'

function Start-GiveUp {
    # A question to Windows' management service (WMI) or to the Task Scheduler has no time limit of its own, and
    # either can stop answering. A second thread waits for the script to be done asking, and ends the run with a
    # Result line when that takes too long. $script:Answered.Set() calls it off.
    param([int]$Seconds, [string]$Text)
    $script:Answered = New-Object -TypeName System.Threading.ManualResetEvent -ArgumentList $false
    $watch = [powershell]::Create()
    [void]$watch.AddScript({
            param($answered, $limit, $line)
            if (-not $answered.WaitOne(1000 * $limit)) {
                [Console]::Out.WriteLine($line)
                [Console]::Out.Flush()
                [Environment]::Exit(1)
            }
        }).AddArgument($script:Answered).AddArgument($Seconds).AddArgument($Text)
    [void]$watch.BeginInvoke()
    # Windows PowerShell does not end while that thread waits, once a CIM cmdlet has been used: it is called off
    # as the host exits. A dry run must not stop this registration, so the preference is off for it.
    $WhatIfPreference = $false
    Set-Variable -Name EasyRMMAnswered -Value $script:Answered -Scope Global
    [void](Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { [void](Get-Variable -Name EasyRMMAnswered -Scope Global -ValueOnly).Set() })
}
Start-GiveUp -Seconds 150 -Text 'Windows'' management service (WMI) did not answer within 150 seconds, so the history could not be read. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# At most this many sleeps and wakes are printed, the newest first.
$limit = 40

function Get-EventData {
    # An event's named values. The names are the same in every language; the event's message is not.
    param($Record)
    $data = @{}
    $xml = [xml]$Record.ToXml()
    foreach ($node in @($xml.Event.EventData.Data)) {
        if ($null -ne $node -and $node.Name) { $data[[string]$node.Name] = [string]$node.'#text' }
    }
    $data
}

function Get-WakeSource {
    # What the Power-Troubleshooter event 1 says woke the computer.
    param($Data)
    $text = [string]$Data['WakeSourceText']
    switch ([string]$Data['WakeSourceType']) {
        '0' { return 'unknown' }
        '1' { return 'the power button' }
        '3' { return 'Windows itself, to go from sleep into hibernation' }
        '5' { return ('a device: {0}' -f $text) }
        '6' { return ('a wake timer: {0}' -f $text) }
        default { return ('source type {0} {1}' -f $Data['WakeSourceType'], $text).Trim() }
    }
}

function Get-Events {
    param([hashtable]$Filter, [int]$Max)
    try {
        @(Get-WinEvent -FilterHashtable $Filter -MaxEvents $Max -ErrorAction Stop)
    } catch {
        # No such event in the log is an answer; so is a log that cannot be read.
        @()
    }
}

Write-Output '== What woke the computer last =='
# The newest wake in the whole System log, however old.
$lastWake = @(Get-Events -Filter @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 } -Max 1)
if ($lastWake.Count -eq 0) {
    Write-Output 'The System event log holds no wake from sleep.'
} else {
    $data = Get-EventData -Record $lastWake[0]
    Write-Output ('{0}: woken by {1}' -f $lastWake[0].TimeCreated.ToString('yyyy-MM-dd HH:mm'), (Get-WakeSource -Data $data))
}
Write-Output ''

Write-Output '== Scheduled tasks that may wake the computer =='
$wakers = @()
$unreadable = 0
try {
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $folders = New-Object 'System.Collections.Generic.Queue[object]'
    $folders.Enqueue($scheduler.GetFolder('\'))
    while ($folders.Count -gt 0) {
        $folder = $folders.Dequeue()
        try {
            foreach ($task in $folder.GetTasks(1)) {
                if ($task.Enabled -and $task.Definition.Settings.WakeToRun) {
                    $next = $task.NextRunTime
                    $wakers += [pscustomobject]@{
                        Task       = [string]$task.Path
                        'Next run' = if ($next.Year -lt 2000) { 'no time set' } else { $next.ToString('yyyy-MM-dd HH:mm') }
                    }
                }
            }
            foreach ($sub in $folder.GetFolders(0)) { $folders.Enqueue($sub) }
        } catch {
            $unreadable++
        }
    }
} catch {
    Write-Output ('The Task Scheduler could not be asked: {0}' -f $_.Exception.Message.Trim())
}
if ($wakers.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($wakers | Sort-Object -Property Task)
}
if ($unreadable -gt 0) { Write-Output ('Task folders that could not be read: {0}.' -f $unreadable) }
Write-Output ''

Write-Output '== Devices that are allowed to wake the computer =='
$devices = @()
try {
    $armed = @(Get-CimInstance -Namespace 'root\wmi' -ClassName MSPower_DeviceWakeEnable -ErrorAction Stop | Where-Object { $_.Enable })
} catch {
    $armed = @()
}
if ($armed.Count -gt 0) {
    $names = @{}
    foreach ($device in @(Get-CimInstance -ClassName Win32_PnPEntity -Property PNPDeviceID, Name -ErrorAction SilentlyContinue)) {
        if ($device.PNPDeviceID) { $names[([string]$device.PNPDeviceID).ToUpperInvariant()] = [string]$device.Name }
    }
    foreach ($one in $armed) {
        # The instance name is the device's identifier with "_0" after it.
        $id = ([string]$one.InstanceName) -replace '_\d+$', ''
        $name = $names[$id.ToUpperInvariant()]
        $devices += [pscustomobject]@{ Device = if ($name) { $name } else { '(no name)' }; Identifier = $id }
    }
}
if ($devices.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($devices | Sort-Object -Property Device, Identifier)
}
Write-Output ''

Write-Output ('== Sleeps and wakes of the last {0} days ==' -f $Days)
$since = (Get-Date).AddDays(-$Days)
$states = @{ '2' = 'sleep (S1)'; '3' = 'sleep (S2)'; '4' = 'sleep'; '5' = 'hibernation'; '6' = 'shutdown' }
$whys = @{ '0' = 'the power button or the lid'; '4' = 'a program asked for it'; '5' = 'Windows asked for it'; '6' = 'the time to hibernate after sleeping was up'; '7' = 'the computer was idle' }
$rows = @()
foreach ($entry in @(Get-Events -Filter @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 42, 506, 507; StartTime = $since } -Max 400)) {
    $data = Get-EventData -Record $entry
    if ($entry.Id -eq 42) {
        $state = [string]$data['TargetState']
        $why = [string]$data['Reason']
        $rows += [pscustomobject]@{
            When   = $entry.TimeCreated
            What   = 'went to ' + $(if ($states.ContainsKey($state)) { $states[$state] } else { 'power state {0}' -f $state })
            Detail = if ($whys.ContainsKey($why)) { $whys[$why] } else { 'reason {0}' -f $why }
        }
    } elseif ($entry.Id -eq 506) {
        $rows += [pscustomobject]@{ When = $entry.TimeCreated; What = 'went to standby with the screen off (Modern Standby)'; Detail = 'reason {0}' -f $data['Reason'] }
    } else {
        $rows += [pscustomobject]@{ When = $entry.TimeCreated; What = 'came back from standby (Modern Standby)'; Detail = 'reason {0}' -f $data['Reason'] }
    }
}
foreach ($entry in @(Get-Events -Filter @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1; StartTime = $since } -Max 400)) {
    $rows += [pscustomobject]@{ When = $entry.TimeCreated; What = 'woke up'; Detail = 'woken by ' + (Get-WakeSource -Data (Get-EventData -Record $entry)) }
}
$wakes = @($rows | Where-Object { $_.What -eq 'woke up' }).Count
if ($rows.Count -eq 0) {
    Write-Output 'None: the computer did not sleep in this time, or does not sleep at all.'
} else {
    $shown = @($rows | Sort-Object -Property When -Descending | Select-Object -First $limit | ForEach-Object {
            [pscustomobject]@{ When = $_.When.ToString('yyyy-MM-dd HH:mm'); What = $_.What; Detail = $_.Detail }
        })
    Write-Table $shown
    if ($rows.Count -gt $limit) { Write-Output ('{0} older entries are not shown.' -f ($rows.Count - $limit)) }
}
Write-Output ''

if ($lastWake.Count -eq 0 -and $rows.Count -eq 0) {
    Write-Output ('Result: this computer has not slept or woken in the last {0} days, and its event log holds no earlier wake; {1} tasks and {2} devices may wake it.' -f $Days, $wakers.Count, $devices.Count)
    exit 0
}
$last = if ($lastWake.Count -gt 0) { 'last woken on {0} by {1}' -f $lastWake[0].TimeCreated.ToString('yyyy-MM-dd HH:mm'), (Get-WakeSource -Data (Get-EventData -Record $lastWake[0])) } else { 'no wake in the event log' }
Write-Output ('Result: {0}; {1} wakes in the last {2} days; {3} tasks and {4} devices may wake it.' -f $last, $wakes, $Days, $wakers.Count, $devices.Count)
exit 0
