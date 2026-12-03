<#
.SYNOPSIS
Makes Windows Search build its index anew: stops the service, marks the index to be rebuilt, and starts it again.

.DESCRIPTION
EasyRMM built-in script win.repair.rebuild-search-index. Changes the computer: the Windows Search service is stopped,
its index is marked to be built anew, and the service is started again, which then throws the old index away and
indexes everything again. Until that is done, which takes hours on a computer with many files, searching finds less.
Nothing else is touched and no restart is needed. With -WhatIf it only says what it would do.
Exit code 0: the index is being rebuilt (or would be), or this computer has no Windows Search to rebuild. Exit code 1:
the service could not be stopped or started, or the index could not be marked.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

$service = Get-Service -Name WSearch -ErrorAction SilentlyContinue
if (-not $service) {
    Write-Output 'Result: this computer has no Windows Search service (on Windows Server it is a feature that is not installed); there is nothing to rebuild.'
    exit 0
}
if ([string]$service.StartType -eq 'Disabled') {
    Write-Output 'Result: the Windows Search service is disabled on this computer, so there is no index in use; nothing was changed.'
    exit 0
}

# Windows Search builds its index anew when it starts and finds that its set-up is not marked as completed.
$key = 'HKLM:\SOFTWARE\Microsoft\Windows Search'
$value = 'SetupCompletedSuccessfully'
$wasRunning = [string]$service.Status -eq 'Running'
$marked = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).$value

Write-Output '== Windows Search =='
Write-Pair 'Service' ('{0}, start type {1}' -f $service.Status, $service.StartType)
Write-Pair 'Index set up' $(if ($marked -eq 1) { 'yes' } elseif ($null -eq $marked) { 'not known' } else { 'no: it is already marked to be built anew' })
Write-Output ''

if (-not $PSCmdlet.ShouldProcess('the Windows Search index', 'stop the service, mark the index to be built anew, start the service')) {
    Write-Output 'Result: nothing was changed (dry run). The Windows Search index would be built anew.'
    exit 0
}

$failure = ''
try {
    if ($wasRunning) {
        Stop-Service -Name WSearch -Force -ErrorAction Stop
        (Get-Service -Name WSearch).WaitForStatus('Stopped', [timespan]::FromSeconds(90))
    }
    Set-ItemProperty -LiteralPath $key -Name $value -Value 0 -Type DWord -ErrorAction Stop
} catch {
    $failure = (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()
} finally {
    # Whatever happened: a service that was running is running again when this script ends.
    if ($wasRunning -and [string](Get-Service -Name WSearch).Status -ne 'Running') {
        try {
            Start-Service -Name WSearch -ErrorAction Stop
        } catch {
            $failure = ($failure + ' The service could not be started again: ' + (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()).Trim()
        }
    }
}

$service = Get-Service -Name WSearch
Write-Output '== Outcome =='
Write-Pair 'Service now' $service.Status
if ($failure) {
    Write-Pair 'Problem' $failure
    Write-Output ''
    Write-Output ('Result: the index was not rebuilt: {0}' -f $failure)
    exit 1
}
if (-not $wasRunning) {
    Write-Output ''
    Write-Output 'Result: the index is marked to be built anew. The Windows Search service was not running and was left so: the index is rebuilt when the service next starts.'
    exit 0
}
# The service marks its set-up as completed again once the new, empty index is in place.
$deadline = (Get-Date).AddSeconds(120)
$done = $false
while ((Get-Date) -lt $deadline) {
    if ((Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).$value -eq 1) {
        $done = $true
        break
    }
    Start-Sleep -Seconds 3
}
Write-Pair 'New index' $(if ($done) { 'in place, and being filled' } else { 'not confirmed within two minutes' })
Write-Output ''
if ($done) {
    Write-Output 'Result: Windows Search threw its index away and is building it anew. Searching finds less until that is done, which can take hours.'
} else {
    Write-Output 'Result: the Windows Search service was restarted with its index marked to be built anew, but did not confirm a new index within two minutes. Searching finds less until the index is built.'
}
exit 0
