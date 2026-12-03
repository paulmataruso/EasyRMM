<#
.SYNOPSIS
Sets how a service starts: automatically, automatically with a delay, by hand or not at all.

.DESCRIPTION
EasyRMM built-in script win.services.set-startup-type. Changes the computer: the service's startup type is
set. The service is not started or stopped by this, and no restart is needed. With -WhatIf it only says what it
would do.
Exit code 0: the startup type is as asked (or already was, or would be set). Exit code 1: the service does not
exist, is one this script does not change, or Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 256)]
    [string]$Name = '',

    [ValidateSet('Automatic', 'AutomaticDelayed', 'Manual', 'Disabled')]
    [string]$StartupType
)

$ErrorActionPreference = 'Stop'

# The EasyRMM agent's own services: the agent, its remote access and its patching engine. The agent sets them up
# itself, and a computer on which they do not start can no longer be reached from the console.
$agentServices = @('EasyRMMAgent', 'EasyRMMMeshAgent', 'EasyPatchAgent')

# Protection, which no built-in script turns off: Microsoft Defender's services, the firewall and the filtering
# engine under it, the Security Center and the event log.
$protectionServices = @('WinDefend', 'WdNisSvc', 'MDCoreSvc', 'Sense', 'webthreatdefsvc', 'SecurityHealthService', 'wscsvc', 'mpssvc', 'BFE', 'EventLog')

# Services without which Windows does not start, nobody can sign in, or nothing can be managed any more.
$windowsNeeds = @('RpcSs', 'RpcEptMapper', 'DcomLaunch', 'BrokerInfrastructure', 'SamSs', 'LSM', 'Power', 'PlugPlay', 'ProfSvc',
    'gpsvc', 'UserManager', 'CoreMessagingRegistrar', 'SystemEventsBroker', 'Schedule', 'Winmgmt')

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Get-Startup {
    # The startup type as the registry holds it: what the service control manager uses at the next start.
    param([string]$ServiceName)
    $startup = [pscustomobject]@{ Type = 'unknown'; Trigger = $false; PerUser = $false; Text = 'unknown' }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services\' + $ServiceName)
    if ($null -eq $key) { return $startup }
    try {
        $start = [int]$key.GetValue('Start', -1)
        $delayed = [int]$key.GetValue('DelayedAutostart', 0) -eq 1
        # 0x80 marks the copy of a per-user service that Windows makes for each person who signs in.
        $startup.PerUser = ([int]$key.GetValue('Type', 0) -band 0x80) -ne 0
        $startup.Trigger = @($key.GetSubKeyNames()) -contains 'TriggerInfo'
    } finally {
        $key.Close()
    }
    if ($start -eq 2 -and $delayed) {
        $startup.Type = 'AutomaticDelayed'
        $startup.Text = 'Automatic (delayed)'
    } elseif ($start -eq 2) {
        $startup.Type = 'Automatic'
        $startup.Text = 'Automatic'
    } elseif ($start -eq 3) {
        $startup.Type = 'Manual'
        $startup.Text = 'Manual'
    } elseif ($start -eq 4) {
        $startup.Type = 'Disabled'
        $startup.Text = 'Disabled'
    }
    if ($startup.Trigger) { $startup.Text += ', and Windows starts it on a trigger' }
    $startup
}

if (-not $Name.Trim()) {
    Write-Output 'Result: no service was named. Give -Name and the service''s name or its exact display name.'
    exit 1
}
if (-not $StartupType) {
    Write-Output 'Result: no startup type was given. Give -StartupType and one of Automatic, AutomaticDelayed, Manual, Disabled.'
    exit 1
}
$Name = $Name.Trim()

# The text is compared as it is: nothing in it is a wildcard.
$all = @(Get-Service)
$found = @($all | Where-Object { $_.Name -eq $Name })
if ($found.Count -eq 0) { $found = @($all | Where-Object { $_.DisplayName -eq $Name }) }
if ($found.Count -eq 0) {
    Write-Output ('Result: this computer has no service with the name or display name "{0}". "Services" lists them.' -f $Name)
    exit 1
}
if ($found.Count -gt 1) {
    Write-Output ('Result: {0} services have the display name "{1}": {2}. Give the service name instead.' -f $found.Count, $Name, (($found | ForEach-Object { $_.Name }) -join ', '))
    exit 1
}
$service = $found[0]
$label = '{0} ({1})' -f $service.Name, $service.DisplayName
$before = Get-Startup -ServiceName $service.Name

Write-Output ('Service:             {0}' -f $label)
Write-Output ('State:               {0}' -f $service.Status)
Write-Output ('Startup type before: {0}' -f $before.Text)

if ($agentServices -contains $service.Name) {
    Write-Output ''
    Write-Output ('Result: refused. {0} is part of the EasyRMM agent, which sets up its own services: use the Repair button on the device''s page in the console.' -f $service.Name)
    exit 1
}
if ($StartupType -ne 'Automatic') {
    $why = ''
    if ($protectionServices -contains $service.Name) {
        $why = 'is part of the computer''s protection (antivirus, firewall, Security Center, event log), which no built-in script turns off'
    } elseif ($windowsNeeds -contains $service.Name) {
        $why = 'is one that Windows needs to start, to sign people in or to be managed'
    } elseif ("$($service.Status)" -eq 'Running' -and -not $service.CanStop) {
        $why = 'is protected by Windows or by its maker: it takes no stop request while it runs'
    }
    if ($why) {
        Write-Output ''
        Write-Output ('Result: refused. {0} {1}. This script only ever sets it to Automatic.' -f $service.Name, $why)
        exit 1
    }
}
if ($before.PerUser) {
    Write-Output ''
    Write-Output ('Result: refused. {0} is the copy of a per-user service that Windows makes for a person who is signed in; a change to it is lost at the next sign-in. Nothing was changed.' -f $service.Name)
    exit 1
}
if ($service.Name.Contains('"')) {
    Write-Output ''
    Write-Output ('Result: refused. The name of {0} holds a double quote, which cannot be handed to sc.exe safely. Nothing was changed.' -f $service.Name)
    exit 1
}
if ($before.Type -eq $StartupType) {
    Write-Output ''
    Write-Output ('Result: the startup type of {0} was already {1}. Nothing was changed.' -f $service.Name, $before.Text)
    exit 0
}

if (-not $PSCmdlet.ShouldProcess($label, ('set the startup type to {0}' -f $StartupType))) {
    Write-Output ''
    Write-Output ('Result: nothing was changed (dry run). The startup type of {0} would be set from {1} to {2}.' -f $service.Name, $before.Type, $StartupType)
    exit 0
}

# Windows PowerShell 5.1's Set-Service knows no delayed start; sc.exe does. Each word is its own argument.
$word = @{ Automatic = 'auto'; AutomaticDelayed = 'delayed-auto'; Manual = 'demand'; Disabled = 'disabled' }[$StartupType]
$sc = Join-Path $env:SystemRoot 'System32\sc.exe'
$said = Invoke-Native -File $sc -Arguments @('config', $service.Name, 'start=', $word)
$after = Get-Startup -ServiceName $service.Name
Write-Output ('Startup type now:    {0}' -f $after.Text)
Write-Output ''
if ($script:NativeExit -ne 0 -or $after.Type -ne $StartupType) {
    $reason = if ($script:NativeExit -eq 5) { 'access was denied: Windows protects this service''s settings' } else { 'sc.exe ended with code {0}' -f $script:NativeExit }
    $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('sc.exe: {0}' -f $_.Trim()) }
    Write-Output ('Result: the startup type of {0} was not changed: {1}.' -f $service.Name, $reason)
    exit 1
}

$service.Refresh()
$hint = ''
if ($StartupType -eq 'Disabled' -and "$($service.Status)" -ne 'Stopped') {
    $hint = ' It is still running: it stays so until it is stopped or the computer restarts.'
} elseif ($StartupType -like 'Automatic*' -and "$($service.Status)" -eq 'Stopped') {
    $hint = ' It is not running now: "Start a service" starts it.'
}
Write-Output ('Result: the startup type of {0} was changed from {1} to {2}.{3}' -f $service.Name, $before.Type, $StartupType, $hint)
exit 0
