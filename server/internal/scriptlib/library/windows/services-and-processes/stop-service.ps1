<#
.SYNOPSIS
Stops a service, with the services that depend on it, and waits until they have stopped.

.DESCRIPTION
EasyRMM built-in script win.services.stop. Changes the computer: the service is stopped, and before it every
running service that depends on it. Startup types are not changed, so Windows starts them again at the next
restart. With -WhatIf it only says what it would do.
Exit code 0: the service is stopped (or already was, or would be). Exit code 1: it does not exist, is one this
script does not stop, or did not stop within a minute.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 256)]
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'

# The EasyRMM agent's own services: the agent, its remote access and its patching engine. This script is run by
# the agent, so stopping one of them from inside would end the script half-way.
$agentServices = @('EasyRMMAgent', 'EasyRMMMeshAgent', 'EasyPatchAgent')

# Protection, which no built-in script turns off: Microsoft Defender's services, the firewall and the filtering
# engine under it, the Security Center and the event log.
$protectionServices = @('WinDefend', 'WdNisSvc', 'MDCoreSvc', 'Sense', 'webthreatdefsvc', 'SecurityHealthService', 'wscsvc', 'mpssvc', 'BFE', 'EventLog')

function Get-Reason {
    # What Windows said when a request failed, with its error number.
    param($ErrorRecord)
    $inner = $ErrorRecord.Exception
    while ($inner.InnerException) { $inner = $inner.InnerException }
    if ($inner -is [System.ComponentModel.Win32Exception]) {
        $known = @{
            5    = 'access was denied'
            1051 = 'services that depend on it are still running'
            1052 = 'the service does not take this request now'
            1053 = 'the service did not answer in time'
        }
        $words = if ($known.ContainsKey($inner.NativeErrorCode)) { $known[$inner.NativeErrorCode] + ' ' } else { '' }
        return ('{0}(Windows error {1}: {2})' -f $words, $inner.NativeErrorCode, $inner.Message.Trim().TrimEnd('.'))
    }
    $inner.Message.Trim().TrimEnd('.')
}

function Get-Dependent {
    # Every service that depends on this one, directly or through another, in the order to stop them:
    # a service comes after the ones that depend on it. Each service is looked at once, which keeps this
    # quick for a service that half of Windows depends on.
    param($Service, [System.Collections.Generic.List[object]]$Into, [System.Collections.Generic.HashSet[string]]$Seen)
    foreach ($dependent in @($Service.DependentServices)) {
        if (-not $Seen.Add([string]$dependent.Name)) { continue }
        Get-Dependent -Service $dependent -Into $Into -Seen $Seen
        $Into.Add($dependent)
    }
}

function Get-Refusal {
    # Why this script does not stop the service, or nothing when it may.
    param([string]$ServiceName)
    if ($agentServices -contains $ServiceName) {
        return ('{0} is part of the EasyRMM agent, which is running this script: use the Repair button on the device''s page in the console.' -f $ServiceName)
    }
    if ($protectionServices -contains $ServiceName) {
        return ('{0} is part of the computer''s protection (antivirus, firewall, Security Center, event log), which no built-in script turns off.' -f $ServiceName)
    }
    ''
}

if (-not $Name.Trim()) {
    Write-Output 'Result: no service was named. Give -Name and the service''s name or its exact display name.'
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

$dependents = New-Object 'System.Collections.Generic.List[object]'
$seen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
Get-Dependent -Service $service -Into $dependents -Seen $seen
$running = @($dependents | Where-Object { "$($_.Status)" -ne 'Stopped' })

Write-Output ('Service: {0}' -f $label)
Write-Output ('State:   {0}' -f $service.Status)
if ($running.Count -gt 0) {
    Write-Output ('Running services that depend on it: {0}' -f (($running | ForEach-Object { $_.Name }) -join ', '))
} else {
    Write-Output 'Running services that depend on it: none'
}
Write-Output ''

$refusal = Get-Refusal -ServiceName $service.Name
if ($refusal) {
    Write-Output ('Result: refused. {0}' -f $refusal)
    exit 1
}
foreach ($dependent in $running) {
    $refusal = Get-Refusal -ServiceName $dependent.Name
    if ($refusal) {
        Write-Output ('Result: refused. Stopping {0} would also stop {1}, which depends on it. {2}' -f $service.Name, $dependent.Name, $refusal)
        exit 1
    }
}

if ("$($service.Status)" -eq 'Stopped') {
    Write-Output ('Result: {0} was already stopped. Nothing was changed.' -f $service.Name)
    exit 0
}
foreach ($one in @($running) + @($service)) {
    if ("$($one.Status)" -eq 'Running' -and -not $one.CanStop) {
        Write-Output ('Result: Windows does not allow {0} to be stopped while it runs (the service takes no stop request). Nothing was changed.' -f $one.Name)
        exit 1
    }
}

$word = if ($running.Count -eq 1) { 'dependent' } else { 'dependents' }
$with = if ($running.Count -gt 0) { ' along with its {0} ({1})' -f $word, (($running | ForEach-Object { $_.Name }) -join ', ') } else { '' }
if (-not $PSCmdlet.ShouldProcess($label, 'stop')) {
    Write-Output ('Result: nothing was changed (dry run). {0} would be stopped{1}.' -f $service.Name, $with)
    exit 0
}

# One minute for all of them: the dependents first, each in its turn, then the service itself.
$deadline = (Get-Date).AddSeconds(60)
foreach ($one in @($running) + @($service)) {
    try {
        $one.Refresh()
        if ("$($one.Status)" -ne 'Stopped' -and "$($one.Status)" -ne 'StopPending') { $one.Stop() }
    } catch {
        Write-Output ''
        Write-Output ('Result: {0} did not stop: {1}. The services listed above as stopped stay stopped.' -f $one.Name, (Get-Reason $_))
        exit 1
    }
    do {
        Start-Sleep -Milliseconds 500
        $one.Refresh()
    } while ("$($one.Status)" -ne 'Stopped' -and (Get-Date) -lt $deadline)
    if ("$($one.Status)" -ne 'Stopped') {
        Write-Output ''
        Write-Output ('Result: {0} did not stop within a minute (state: {1}). The services listed above as stopped stay stopped.' -f $one.Name, $one.Status)
        exit 1
    }
    Write-Output ('Stopped: {0}' -f $one.Name)
}

Write-Output ''
Write-Output ('Result: {0} was stopped{1}.' -f $service.Name, $with)
exit 0
