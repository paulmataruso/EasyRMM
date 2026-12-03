<#
.SYNOPSIS
Lists the services that are set to start automatically and are not running, and fails when there is one.

.DESCRIPTION
EasyRMM built-in script win.services.stopped-automatic-check. Read-only.
Not counted: services that Windows starts on a trigger, delayed-start services in the first ten minutes after
Windows started, the services of a signed-in user, and a few that stop by themselves when they have nothing to do.
Exit code 0: every automatic service that should be running is. Exit code 1: at least one is not.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so the services could not be checked. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Automatic services without a trigger that stop by themselves when they have nothing to do. Windows lists them
# as stopped on a healthy computer, so they are not counted.
$stopsWhenIdle = @(
    'MapsBroker',                       # Downloaded Maps Manager: runs while it updates offline maps
    'sppsvc',                           # Software Protection: runs while Windows checks its licence
    'RemoteRegistry',                   # stops after ten minutes without a caller
    'BITS',                             # Background Intelligent Transfer: runs while there are transfers
    'wuauserv',                         # Windows Update: runs while it scans or installs
    'TrustedInstaller',                 # Windows Modules Installer: runs while Windows is serviced
    'ShellHWDetection',                 # Shell Hardware Detection (AutoPlay): commonly stopped on servers
    'gupdate',                          # Google Update: runs while it looks for an update
    'edgeupdate',                       # Microsoft Edge Update, likewise
    'dbupdate',                         # Dropbox Update, likewise
    'brave',                            # Brave Update, likewise
    'clr_optimization_v4.0.30319_32',   # .NET's compiler of native images: runs after a .NET update
    'clr_optimization_v4.0.30319_64'
)
# The same, for services whose name ends in a version number that changes with every update.
$stopsWhenIdlePrefixes = @('GoogleUpdaterService', 'GoogleUpdaterInternalService')

# What the service control manager's usual exit codes mean.
$meanings = @{
    0    = 'ended without an error'
    2    = 'its program file was not found'
    3    = 'its program path was not found'
    5    = 'access was denied'
    1053 = 'did not answer the start request in time'
    1064 = 'an error in the service while it handled a request'
    1066 = 'the service reported an error of its own'
    1067 = 'its process ended unexpectedly'
    1068 = 'a service it depends on did not start'
    1069 = 'it could not sign in with its account'
    1077 = 'no start was attempted since Windows started'
    1079 = 'its account differs from that of the other services in its process'
}

function Get-ServiceSetting {
    # What only the registry says about a service: delayed start, start on a trigger, and whether it is the copy
    # of a per-user service that Windows makes for each person who signs in (0x80 in its type).
    param([string]$ServiceName)
    $setting = [pscustomobject]@{ Delayed = $false; Trigger = $false; PerUser = $false }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services\' + $ServiceName)
    if ($null -eq $key) { return $setting }
    try {
        $setting.Delayed = [int]$key.GetValue('DelayedAutostart', 0) -eq 1
        $setting.PerUser = ([int]$key.GetValue('Type', 0) -band 0x80) -ne 0
        $setting.Trigger = @($key.GetSubKeyNames()) -contains 'TriggerInfo'
    } finally {
        $key.Close()
    }
    $setting
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$upMinutes = [math]::Floor(((Get-Date) - $os.LastBootUpTime).TotalMinutes)
$justStarted = $upMinutes -lt 10

$candidates = @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode = 'Auto' AND State <> 'Running'" | Sort-Object -Property Name)
$problems = @()
$skipped = @()
foreach ($service in $candidates) {
    $setting = Get-ServiceSetting -ServiceName $service.Name
    $delayed = $setting.Delayed
    $reason = ''
    if ($setting.Trigger) {
        $reason = 'started on a trigger'
    } elseif ($setting.PerUser) {
        $reason = 'a signed-in user''s service'
    } elseif ($stopsWhenIdle -contains $service.Name -or @($stopsWhenIdlePrefixes | Where-Object { $service.Name.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) {
        $reason = 'stops when idle'
    } elseif ($delayed -and $justStarted) {
        $reason = 'delayed start, Windows started {0} minutes ago' -f $upMinutes
    }
    if ($reason) {
        $skipped += [pscustomobject]@{ Name = $service.Name; 'Display name' = $service.DisplayName; 'Not counted because' = $reason }
        continue
    }
    $code = [int64]$service.ExitCode
    $meaning = if ($meanings.ContainsKey([int]$code)) { $meanings[[int]$code] } else { 'error {0}' -f $code }
    if ($code -eq 1066) { $meaning = 'the service reported its own error {0}' -f $service.ServiceSpecificExitCode }
    $problems += [pscustomobject]@{
        Name           = $service.Name
        'Display name' = $service.DisplayName
        State          = $service.State
        Startup        = if ($delayed) { 'Automatic (delayed)' } else { 'Automatic' }
        'Exit code'    = $code
        Meaning        = $meaning
        Account        = $service.StartName
    }
}

$automatic = @(Get-CimInstance -ClassName Win32_Service -Filter "StartMode = 'Auto'").Count
Write-Output '== Automatic services that are not running =='
if ($problems.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table $problems
}
Write-Output ''
if ($skipped.Count -gt 0) {
    Write-Output '== Not running, and not counted =='
    Write-Table $skipped
    Write-Output ''
}

if ($problems.Count -gt 0) {
    $names = ($problems | ForEach-Object { $_.Name }) -join ', '
    if ($problems.Count -eq 1) {
        Write-Output ('Result: 1 automatic service that should be running is not: {0} ({1} automatic services in all).' -f $names, $automatic)
    } else {
        Write-Output ('Result: {0} automatic services that should be running are not: {1} ({2} automatic services in all).' -f $problems.Count, $names, $automatic)
    }
    exit 1
}
Write-Output ('Result: every automatic service that should be running is ({0} automatic services in all, {1} stopped by design).' -f $automatic, $skipped.Count)
exit 0
