<#
.SYNOPSIS
Restarts the print spooler, the Windows service that all printing goes through, and reports its state and waiting jobs.

.DESCRIPTION
EasyRMM built-in script win.printing.restart-spooler. Changes the computer: the Print Spooler service is stopped and
started again (or started, when it was not running). For the few seconds that takes, nothing can print. Printers,
drivers and ports are not touched, and no restart of the computer is needed. The script deletes no job, but Windows
does not always keep the waiting jobs over a restart of the spooler: the script says how many waited before and after.
Exit code 0: the print spooler is running again, or it is disabled on this computer and was left off.
Exit code 1: the print spooler did not stop, or is not running afterwards.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Get-SpoolerService {
    Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
}

# How many jobs wait on all printers; '-' when the spooler cannot be asked.
function Get-WaitingJobCount {
    if (-not (Get-Command -Name Get-PrintJob -ErrorAction SilentlyContinue)) { return '-' }
    $count = 0
    foreach ($printer in @(Get-Printer -ErrorAction SilentlyContinue)) {
        $count += @(Get-PrintJob -PrinterName $printer.Name -ErrorAction SilentlyContinue).Count
    }
    $count
}

$before = Get-SpoolerService
if ($null -eq $before) {
    Write-Output 'Result: this computer has no print spooler, so there is nothing to restart.'
    exit 0
}
$wasRunning = $before.State -eq 'Running'
$jobsBefore = if ($wasRunning) { Get-WaitingJobCount } else { '-' }
Write-Output ('Before: {0} (start type {1}, process {2}), jobs waiting: {3}' -f $before.State, $before.StartMode, $before.ProcessId, $jobsBefore)

if ($before.StartMode -eq 'Disabled') {
    Write-Output ''
    Write-Output 'Result: nothing was restarted: the print spooler is disabled on this computer, which is how a computer is kept from printing. It was left off.'
    exit 0
}

# Services that need the spooler stop with it; the ones that were running are started again afterwards.
$dependents = @(Get-Service -Name Spooler -DependentServices | Where-Object { $_.Status -eq 'Running' } | ForEach-Object { $_.Name })
$problem = ''
try {
    if ($before.State -ne 'Stopped') {
        Stop-Service -Name Spooler -Force -NoWait
        (Get-Service -Name Spooler).WaitForStatus('Stopped', [timespan]::FromSeconds(90))
    }
} catch {
    $problem = 'It did not stop within 90 seconds: {0}' -f $_.Exception.Message
} finally {
    # Whatever happened, the computer must be able to print again.
    try {
        Start-Service -Name Spooler
        foreach ($name in $dependents) { Start-Service -Name $name -ErrorAction SilentlyContinue }
    } catch {
        $problem = ($problem + ' It did not start: ' + $_.Exception.Message).Trim()
    }
}

$after = Get-SpoolerService
$jobsAfter = if ($after.State -eq 'Running') { Get-WaitingJobCount } else { '-' }
Write-Output ('After:  {0} (start type {1}, process {2}), jobs waiting: {3}' -f $after.State, $after.StartMode, $after.ProcessId, $jobsAfter)
if ($dependents.Count -gt 0) { Write-Output ('Restarted with it, since they need the spooler: {0}' -f ($dependents -join ', ')) }
Write-Output ''

if ($after.State -ne 'Running') {
    Write-Output ('Result: THE PRINT SPOOLER IS NOT RUNNING (state {0}): nothing can print. {1}' -f $after.State, $problem)
    exit 1
}
if ($wasRunning -and $after.ProcessId -eq $before.ProcessId) {
    Write-Output ('Result: the print spooler was NOT restarted: it is still the same process ({0}). {1}' -f $after.ProcessId, $problem)
    exit 1
}
if ($wasRunning) {
    Write-Output ('Result: the print spooler was restarted and is running; jobs waiting: {0} before, {1} after.' -f $jobsBefore, $jobsAfter)
} else {
    Write-Output ('Result: the print spooler, which was {0}, was started and is running; jobs waiting: {1}.' -f $before.State.ToLowerInvariant(), $jobsAfter)
}
exit 0
