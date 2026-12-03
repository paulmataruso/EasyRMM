<#
.SYNOPSIS
Starts a service and waits until it runs.

.DESCRIPTION
EasyRMM built-in script win.services.start. Changes the computer: the service is started, and Windows starts the
services it depends on with it. Its startup type is not changed. With -WhatIf it only says what it would do.
Exit code 0: the service runs (or already did, or would be started). Exit code 1: it does not exist, is disabled,
is one this script does not touch, or did not start.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 256)]
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'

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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so nothing was started. Look at the computer: WMI may have stopped responding.'

# The EasyRMM agent's own services: the agent, its remote access and its patching engine. The agent looks after
# them itself, and a script that the agent runs must not get in its way.
$agentServices = @('EasyRMMAgent', 'EasyRMMMeshAgent', 'EasyPatchAgent')

function Get-Reason {
    # What Windows said when a request failed, with its error number.
    param($ErrorRecord)
    $inner = $ErrorRecord.Exception
    while ($inner.InnerException) { $inner = $inner.InnerException }
    if ($inner -is [System.ComponentModel.Win32Exception]) {
        $known = @{
            5    = 'access was denied'
            1053 = 'the service did not answer the start request in time'
            1058 = 'the service, or one it depends on, is disabled'
            1068 = 'a service it depends on did not start'
            1069 = 'the service could not sign in with its account'
        }
        $words = if ($known.ContainsKey($inner.NativeErrorCode)) { $known[$inner.NativeErrorCode] + ' ' } else { '' }
        return ('{0}(Windows error {1}: {2})' -f $words, $inner.NativeErrorCode, $inner.Message.Trim().TrimEnd('.'))
    }
    $inner.Message.Trim().TrimEnd('.')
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
$startup = if ($config.StartMode -eq 'Auto') { 'Automatic' } else { $config.StartMode }

Write-Output ('Service:      {0}' -f $label)
Write-Output ('State:        {0}' -f $service.Status)
Write-Output ('Startup type: {0}' -f $startup)
Write-Output ''

if ($agentServices -contains $service.Name) {
    Write-Output ('Result: refused. {0} is part of the EasyRMM agent, which looks after its own services: use the Repair button on the device''s page in the console.' -f $service.Name)
    exit 1
}
if ("$($service.Status)" -eq 'Running') {
    Write-Output ('Result: {0} was already running (process ID {1}). Nothing was changed.' -f $service.Name, $config.ProcessId)
    exit 0
}
if ($config.StartMode -eq 'Disabled') {
    Write-Output ('Result: {0} is disabled, so Windows will not start it. Change its startup type first with "Set a service''s startup type".' -f $service.Name)
    exit 1
}

$paused = "$($service.Status)" -eq 'Paused'
$verb = if ($paused) { 'resume' } else { 'start' }
$done = if ($paused) { 'resumed' } else { 'started' }
[void]$script:Answered.Set()
if (-not $PSCmdlet.ShouldProcess($label, $verb)) {
    Write-Output ('Result: nothing was changed (dry run). {0} would be {1}.' -f $service.Name, $done)
    exit 0
}

try {
    if ($paused) { $service.Continue() } else { $service.Start() }
} catch {
    Write-Output ('Result: {0} did not {1}: {2}.' -f $service.Name, $verb, (Get-Reason $_))
    exit 1
}

# Up to a minute for the service to say that it runs.
$deadline = (Get-Date).AddSeconds(60)
do {
    Start-Sleep -Milliseconds 500
    $service.Refresh()
    $state = "$($service.Status)"
} while ($state -ne 'Running' -and $state -ne 'Stopped' -and (Get-Date) -lt $deadline)

$config = Get-CimInstance -ClassName Win32_Service -Filter $filter
Write-Output ('State now:    {0}' -f $config.State)
if ($state -eq 'Running') {
    Write-Output ('Result: {0} was {1} and is running (process ID {2}).' -f $service.Name, $done, $config.ProcessId)
    exit 0
}
if ($state -eq 'Stopped') {
    if ($config.ExitCode -eq 0) {
        Write-Output ('Result: {0} started and stopped again by itself without an error. Some services stop when they have nothing to do.' -f $service.Name)
        exit 0
    }
    $code = if ($config.ExitCode -eq 1066) { 'its own error {0}' -f $config.ServiceSpecificExitCode } else { 'error {0}' -f $config.ExitCode }
    Write-Output ('Result: {0} started and stopped again with {1}. The System event log says more.' -f $service.Name, $code)
    exit 1
}
Write-Output ('Result: {0} was asked to {1} and is still not running after a minute (state: {2}).' -f $service.Name, $verb, $config.State)
exit 1
