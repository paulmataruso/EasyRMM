<#
.SYNOPSIS
Restarts a service, together with the running services that depend on it.

.DESCRIPTION
EasyRMM built-in script win.services.restart. Changes the computer: the service is stopped and started again, and
so is every running service that depends on it. Startup types are not changed. A service that was not running is
started. With -WhatIf it only says what it would do.
Exit code 3: a Hyper-V operation holds this computer and the service is one Hyper-V needs, so nothing was done.
Exit code 0: the service and the dependents that ran before are running again (or would be restarted).
Exit code 1: it does not exist, is disabled, is one this script does not stop, or did not stop or start
within a minute each.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 256)]
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'

# A Hyper-V operation runs, or stopped half-way, on this computer (ADR-0099 section 1b.4): a restart now could damage a virtual machine.
# Its hold is in the registry, written by the operation before it began. By this computer's own clock a hold is live while the
# operation is under its ceiling and has not stalled; a hold that cannot be read counts as live. No hold at all is not a hold.
function Test-HyperVHold {
    try {
        $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $holds = $root.OpenSubKey('SOFTWARE\EasyRMM\HyperV\Hold')
        if ($null -eq $holds) { return $false }
        $now = [datetime]::UtcNow
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        foreach ($id in $holds.GetSubKeyNames()) {
            $live = $true
            try {
                $h = ConvertFrom-Json -InputObject ([string]($holds.OpenSubKey($id).GetValue('hold')))
                $started = [datetime]::Parse([string]$h.startedAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $last = [datetime]::Parse([string]$h.lastProgressAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $live = ((($now - $started).TotalSeconds -lt [double]$h.ceilingSeconds) -and (($now - $last).TotalSeconds -lt [double]$h.stalledLimitSeconds))
            } catch { $live = $true }
            if ($live) { return $true }
        }
    } catch { return $true }
    return $false
}
if ((@('vmms', 'vmcompute', 'clussvc', 'bits', 'winmgmt') -contains $Name.Trim()) -and (Test-HyperVHold)) {
    Write-Output 'Result: held by a Hyper-V operation; not run. A virtual machine operation is running or stopped half-way on this computer, and this service is one Hyper-V needs. Nothing was changed.'
    exit 3
}

# Under -WhatIf, PowerShell would also "not do" the loading of its CIM cmdlets and print a line for each alias
# they define. Load them first, with the dry run off for that moment only.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    $WhatIfPreference = $true
}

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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so nothing was restarted. Look at the computer: WMI may have stopped responding.'

# The EasyRMM agent's own services: the agent, its remote access and its patching engine. This script is run by
# the agent, so restarting one of them from inside would end the script half-way.
$agentServices = @('EasyRMMAgent', 'EasyRMMMeshAgent', 'EasyPatchAgent')

# Protection, which no built-in script turns off, not even for the moment of a restart: Microsoft Defender's
# services, the firewall and the filtering engine under it, the Security Center and the event log.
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
            1058 = 'the service, or one it depends on, is disabled'
            1068 = 'a service it depends on did not start'
            1069 = 'the service could not sign in with its account'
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
    # Why this script does not restart the service, or nothing when it may.
    param([string]$ServiceName)
    if ($agentServices -contains $ServiceName) {
        return ('{0} is part of the EasyRMM agent, which is running this script: use the Repair button on the device''s page in the console.' -f $ServiceName)
    }
    if ($protectionServices -contains $ServiceName) {
        return ('{0} is part of the computer''s protection (antivirus, firewall, Security Center, event log), which no built-in script stops, not even to restart it.' -f $ServiceName)
    }
    ''
}

function Wait-State {
    # Waits until the service is in one of the states or the deadline has passed, and returns its state then.
    param($Service, [string[]]$Until, [datetime]$Deadline)
    do {
        Start-Sleep -Milliseconds 500
        $Service.Refresh()
    } while ($Until -notcontains "$($Service.Status)" -and (Get-Date) -lt $Deadline)
    "$($Service.Status)"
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
$filter = "Name = '{0}'" -f ($service.Name -replace "'", "''")
$config = Get-CimInstance -ClassName Win32_Service -Filter $filter
$oldProcess = $config.ProcessId

$dependents = New-Object 'System.Collections.Generic.List[object]'
$seen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
Get-Dependent -Service $service -Into $dependents -Seen $seen
$running = @($dependents | Where-Object { "$($_.Status)" -eq 'Running' })
$unsettled = @($dependents | Where-Object { "$($_.Status)" -ne 'Running' -and "$($_.Status)" -ne 'Stopped' })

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
        Write-Output ('Result: refused. Restarting {0} would also restart {1}, which depends on it. {2}' -f $service.Name, $dependent.Name, $refusal)
        exit 1
    }
}
if ($config.StartMode -eq 'Disabled') {
    Write-Output ('Result: {0} is disabled, so Windows would not start it again. Change its startup type first with "Set a service''s startup type".' -f $service.Name)
    exit 1
}
$state = "$($service.Status)"
if ($state -ne 'Running' -and $state -ne 'Stopped') {
    Write-Output ('Result: {0} is in the state {1}, between running and stopped. Nothing was changed: look again in a moment.' -f $service.Name, $state)
    exit 1
}
if ($unsettled.Count -gt 0) {
    Write-Output ('Result: {0}, which depends on {1}, is in the state {2}, between running and stopped. Nothing was changed: look again in a moment.' -f $unsettled[0].Name, $service.Name, $unsettled[0].Status)
    exit 1
}
foreach ($one in @($running) + @($service)) {
    if ("$($one.Status)" -eq 'Running' -and -not $one.CanStop) {
        Write-Output ('Result: Windows does not allow {0} to be stopped while it runs (the service takes no stop request), so it cannot be restarted without restarting the computer. Nothing was changed.' -f $one.Name)
        exit 1
    }
}

[void]$script:Answered.Set()
$word = if ($running.Count -eq 1) { 'dependent' } else { 'dependents' }
$with = if ($running.Count -gt 0) { ' along with its {0} ({1})' -f $word, (($running | ForEach-Object { $_.Name }) -join ', ') } else { '' }
$verb = if ($state -eq 'Stopped') { 'start' } else { 'restart' }
if (-not $PSCmdlet.ShouldProcess($label, $verb)) {
    Write-Output ('Result: nothing was changed (dry run). {0} would be {1}ed{2}.' -f $service.Name, $verb, $with)
    exit 0
}

# Up to a minute for all of them to stop: the dependents first, each in its turn, then the service itself.
if ($state -eq 'Running') {
    $deadline = (Get-Date).AddSeconds(60)
    foreach ($one in @($running) + @($service)) {
        try {
            $one.Refresh()
            if ("$($one.Status)" -ne 'Stopped' -and "$($one.Status)" -ne 'StopPending') { $one.Stop() }
        } catch {
            Write-Output ''
            Write-Output ('Result: {0} did not stop: {1}. Nothing was started again, and the services listed above as stopped stay stopped.' -f $one.Name, (Get-Reason $_))
            exit 1
        }
        if ((Wait-State -Service $one -Until @('Stopped') -Deadline $deadline) -ne 'Stopped') {
            Write-Output ''
            Write-Output ('Result: {0} did not stop within a minute (state: {1}), so nothing was started again. The services listed above as stopped stay stopped.' -f $one.Name, $one.Status)
            exit 1
        }
        Write-Output ('Stopped: {0}' -f $one.Name)
    }
}

# Then up to a minute to start: the service first, then its dependents in the opposite order.
$deadline = (Get-Date).AddSeconds(60)
$again = @($running)
[array]::Reverse($again)
$notStarted = @()
foreach ($one in @($service) + $again) {
    $reason = ''
    try {
        $one.Refresh()
        if ("$($one.Status)" -ne 'Running' -and "$($one.Status)" -ne 'StartPending') { $one.Start() }
    } catch {
        $reason = Get-Reason $_
    }
    if (-not $reason) {
        $now = Wait-State -Service $one -Until @('Running', 'Stopped') -Deadline $deadline
        if ($now -eq 'Stopped') {
            $reason = 'it started and stopped again'
        } elseif ($now -ne 'Running') {
            $reason = 'it is in the state {0} after a minute' -f $now
        }
    }
    if ($reason) {
        Write-Output ('NOT started: {0}: {1}' -f $one.Name, $reason)
        $notStarted += $one.Name
        # Nothing that depends on a service that is down can start.
        if ($one.Name -eq $service.Name) {
            $notStarted += @($again | ForEach-Object { $_.Name })
            break
        }
    } else {
        Write-Output ('Started: {0}' -f $one.Name)
    }
}

$config = Get-CimInstance -ClassName Win32_Service -Filter $filter
Write-Output ''
$before = if ($oldProcess) { $oldProcess } else { 'none' }
$after = if ($config.ProcessId) { $config.ProcessId } else { 'none' }
Write-Output ('Process ID before: {0}, now: {1}' -f $before, $after)
if ($notStarted.Count -gt 0) {
    $what = if ($verb -eq 'start') { 'was not running' } else { 'was stopped' }
    Write-Output ('Result: {0} {1}, and these did not start: {2}. They are down now: the System event log says why.' -f $service.Name, $what, ($notStarted -join ', '))
    exit 1
}
Write-Output ('Result: {0} was {1}ed{2} and is running.' -f $service.Name, $verb, $with)
exit 0
