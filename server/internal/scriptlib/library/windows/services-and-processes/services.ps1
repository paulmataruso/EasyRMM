<#
.SYNOPSIS
Lists the computer's services: state, startup type, account and process ID.

.DESCRIPTION
EasyRMM built-in script win.services.list. Read-only.
Exit code 0 always, also when no service matches, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(0, 100)]
    [string]$Name = '',

    [ValidateSet('Running', 'Stopped')]
    [string]$State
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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so the services could not be listed. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-ServiceSetting {
    # What only the registry says about a service: delayed start, and whether Windows starts it on a trigger.
    param([string]$ServiceName)
    $setting = [pscustomobject]@{ Delayed = $false; Trigger = $false }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services\' + $ServiceName)
    if ($null -eq $key) { return $setting }
    try {
        $setting.Delayed = [int]$key.GetValue('DelayedAutostart', 0) -eq 1
        $setting.Trigger = @($key.GetSubKeyNames()) -contains 'TriggerInfo'
    } finally {
        $key.Close()
    }
    $setting
}

$all = @(Get-CimInstance -ClassName Win32_Service | Sort-Object -Property Name)
$wanted = $all
if ($Name) {
    # The text is looked for as it is: nothing in it is a wildcard.
    $wanted = @($wanted | Where-Object {
            $_.Name.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            ($_.DisplayName -and $_.DisplayName.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0)
        })
}
if ($State) {
    $wanted = @($wanted | Where-Object { $_.State -eq $State })
}

$filter = @()
if ($Name) { $filter += 'name contains "{0}"' -f $Name }
if ($State) { $filter += 'state {0}' -f $State }

if ($wanted.Count -eq 0) {
    Write-Output ('Result: none of the {0} services matches ({1}).' -f $all.Count, ($filter -join ', '))
    exit 0
}

$rows = @(foreach ($service in $wanted) {
        $setting = Get-ServiceSetting -ServiceName $service.Name
        $startup = if ($service.StartMode -eq 'Auto') { 'Automatic' } else { $service.StartMode }
        $extra = @()
        if ($setting.Delayed -and $service.StartMode -eq 'Auto') { $extra += 'delayed' }
        if ($setting.Trigger) { $extra += 'trigger' }
        if ($extra.Count -gt 0) { $startup = '{0} ({1})' -f $startup, ($extra -join ', ') }
        [pscustomobject]@{
            Name           = $service.Name
            'Display name' = $service.DisplayName
            State          = $service.State
            Startup        = $startup
            Account        = $service.StartName
            PID            = if ($service.ProcessId) { $service.ProcessId } else { '' }
        }
    })
Write-Table $rows
Write-Output ''

$running = @($wanted | Where-Object { $_.State -eq 'Running' }).Count
$automatic = @($wanted | Where-Object { $_.StartMode -eq 'Auto' }).Count
$disabled = @($wanted | Where-Object { $_.StartMode -eq 'Disabled' }).Count
if ($filter.Count -gt 0) {
    $match = if ($wanted.Count -eq 1) { 'matches' } else { 'match' }
    Write-Output ('Result: {0} of {1} services {2} ({3}): {4} running, {5} not; {6} automatic, {7} disabled.' -f $wanted.Count, $all.Count, $match, ($filter -join ', '), $running, ($wanted.Count - $running), $automatic, $disabled)
} else {
    Write-Output ('Result: {0} services: {1} running, {2} not; {3} automatic, {4} disabled.' -f $all.Count, $running, ($all.Count - $running), $automatic, $disabled)
}
exit 0
