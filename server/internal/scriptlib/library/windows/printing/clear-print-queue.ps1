<#
.SYNOPSIS
Removes the print jobs that are waiting: on one printer, or all of them by emptying the print spooler's folder.

.DESCRIPTION
EasyRMM built-in script win.printing.clear-print-queue. Changes the computer.
With -PrinterName: that printer's waiting jobs are removed, and the print spooler is left alone.
Without it: the print spooler is stopped, the spool files of every waiting job are deleted, and the spooler is started
again, whatever happens in between. That clears jobs that cannot be removed in any other way; for the few seconds
it takes, nothing can print. Printers, drivers and ports are not touched, and no restart is needed.
With -WhatIf it only says what it would remove.
Exit code 0: the jobs were removed (or would be), or there was none.
Exit code 1: no such printer, jobs or files are still there, or the print spooler is not running afterwards.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$PrinterName = ''
)

$ErrorActionPreference = 'Stop'

# -WhatIf also applies to the modules PowerShell loads on the way: load them first, with the preference off for that.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    Import-Module -Name PrintManagement -ErrorAction SilentlyContinue
    $WhatIfPreference = $true
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-SpoolerService {
    Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
}

# "1 job", "3 jobs".
function Format-Count {
    param([int]$Number, [string]$One, [string]$Many)
    if ($Number -eq 1) { return '1 ' + $One }
    '{0} {1}' -f $Number, $Many
}

# Every job waiting on every printer; an empty list when the spooler cannot be asked.
function Get-WaitingJob {
    if (-not (Get-Command -Name Get-PrintJob -ErrorAction SilentlyContinue)) { return }
    foreach ($printer in @(Get-Printer -ErrorAction SilentlyContinue)) {
        Get-PrintJob -PrinterName $printer.Name -ErrorAction SilentlyContinue
    }
}

$spooler = Get-SpoolerService
if ($null -eq $spooler) {
    Write-Output 'Result: this computer has no print spooler, so there is no print queue to clear.'
    exit 0
}
$PrinterName = $PrinterName.Trim()

if ($PrinterName -ne '') {
    # One printer: its jobs are removed through the spooler, which keeps running.
    if ($spooler.State -ne 'Running') {
        Write-Output ('Result: nothing was removed: the print spooler is not running (state {0}), so it cannot be asked for the jobs of one printer. Run the script without -PrinterName to empty the spooler''s folder and start it.' -f $spooler.State)
        exit 1
    }
    if (-not (Get-Command -Name Get-PrintJob -ErrorAction SilentlyContinue)) {
        Write-Output 'Result: nothing was removed: this Windows has no print management commands (Get-PrintJob). Run the script without -PrinterName instead.'
        exit 1
    }
    $printers = @(Get-Printer | Sort-Object -Property Name)
    # Compared as text, so that * and ? in a name mean themselves.
    $printer = @($printers | Where-Object { $_.Name -eq $PrinterName })
    if ($printer.Count -ne 1) {
        Write-Output ('This computer has no printer called "{0}". Its printers:' -f $PrinterName)
        if ($printers.Count -gt 0) { Write-Table ($printers | Select-Object -Property Name, JobCount) } else { Write-Output 'None.' }
        Write-Output ''
        Write-Output ('Result: nothing was removed: there is no printer called "{0}".' -f $PrinterName)
        exit 1
    }
    $printer = $printer[0]
    $jobs = @(Get-PrintJob -PrinterName $printer.Name)
    if ($jobs.Count -eq 0) {
        Write-Output ('Result: nothing was removed: no job is waiting on {0}.' -f $printer.Name)
        exit 0
    }
    Write-Output ('== Jobs waiting on {0} ==' -f $printer.Name)
    Write-Table ($jobs | ForEach-Object {
        [pscustomobject]@{
            Job       = $_.Id
            Document  = if ("$($_.DocumentName)".Length -gt 60) { "$($_.DocumentName)".Substring(0, 57) + '...' } else { $_.DocumentName }
            User      = $_.UserName
            Status    = "$($_.JobStatus)"
            Submitted = $_.SubmittedTime.ToString('yyyy-MM-dd HH:mm')
        }
    })
    Write-Output ''
    if (-not $PSCmdlet.ShouldProcess(('{0} on {1}' -f (Format-Count $jobs.Count 'waiting job' 'waiting jobs'), $printer.Name), 'remove')) {
        Write-Output ('Result: nothing was changed (dry run): {0} on {1} would be removed.' -f (Format-Count $jobs.Count 'job' 'jobs'), $printer.Name)
        exit 0
    }
    foreach ($job in $jobs) {
        # A job that ended by itself in the meantime is gone, which is what was wanted.
        Remove-PrintJob -PrinterName $printer.Name -ID $job.Id -ErrorAction SilentlyContinue
    }
    # A job that was being sent to the printer takes a moment to go. Wait for it, half a minute at most.
    $ids = @($jobs | ForEach-Object { $_.Id })
    $deadline = (Get-Date).AddSeconds(30)
    do {
        Start-Sleep -Seconds 2
        $left = @(Get-PrintJob -PrinterName $printer.Name -ErrorAction SilentlyContinue | Where-Object { $ids -contains $_.Id })
    } while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)
    if ($left.Count -gt 0) {
        Write-Output ('Result: {0} of {1} jobs on {2} were removed; {3} are still there (status: {4}). Run the script without -PrinterName to clear them by emptying the spooler''s folder.' -f ($jobs.Count - $left.Count), $jobs.Count, $printer.Name, $left.Count, "$($left[0].JobStatus)")
        exit 1
    }
    Write-Output ('Result: {0} removed from {1}. The print spooler was not restarted.' -f (Format-Count $jobs.Count 'job was' 'jobs were'), $printer.Name)
    exit 0
}

# Every printer: empty the spooler's folders while the spooler is stopped.
# A job is two files there, <number>.SHD (what the job is) and <number>.SPL (what is to be printed).
$folders = @()
$printKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Printers'
$default = (Get-ItemProperty -LiteralPath $printKey -ErrorAction SilentlyContinue).DefaultSpoolDirectory
if (-not $default) { $default = Join-Path $env:SystemRoot 'System32\spool\PRINTERS' }
$folders += $default
# A printer can have a spool folder of its own.
Get-ChildItem -LiteralPath $printKey -ErrorAction SilentlyContinue | ForEach-Object {
    $own = (Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).SpoolDirectory
    if ($own) { $folders += $own }
}
$folders = @($folders | Sort-Object -Unique | Where-Object { Test-Path -LiteralPath $_ -PathType Container })

function Get-SpoolFile {
    foreach ($folder in $folders) {
        Get-ChildItem -LiteralPath $folder -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.SHD' -or $_.Extension -eq '.SPL' }
    }
}

$wasRunning = $spooler.State -eq 'Running'
$disabled = $spooler.StartMode -eq 'Disabled'
$jobsBefore = if ($wasRunning) { @(Get-WaitingJob).Count } else { @(Get-SpoolFile | Where-Object { $_.Extension -eq '.SHD' }).Count }
$files = @(Get-SpoolFile)

Write-Output ('Print spooler:  {0} (start type {1})' -f $spooler.State, $spooler.StartMode)
Write-Output ('Spool folder:   {0}' -f ($folders -join ', '))
Write-Output ('Jobs waiting:   {0}' -f $jobsBefore)
Write-Output ('Spool files:    {0} ({1} KB)' -f $files.Count, [math]::Ceiling((($files | Measure-Object -Property Length -Sum).Sum) / 1KB))
Write-Output ''

if ($files.Count -eq 0 -and $jobsBefore -eq 0 -and ($wasRunning -or $disabled)) {
    Write-Output ('Result: nothing was changed: no print job is waiting. The print spooler was left as it is ({0}).' -f $spooler.State)
    exit 0
}

if (-not $PSCmdlet.ShouldProcess(('the print spooler and its {0}' -f (Format-Count $files.Count 'spool file' 'spool files')), 'stop the spooler, delete the files, start the spooler')) {
    Write-Output ('Result: nothing was changed (dry run): {0} ({1}) would be removed, and the print spooler restarted.' -f (Format-Count $jobsBefore 'waiting job' 'waiting jobs'), (Format-Count $files.Count 'spool file' 'spool files'))
    exit 0
}

# Services that need the spooler stop with it; the ones that were running are started again afterwards.
$dependents = @(Get-Service -Name Spooler -DependentServices | Where-Object { $_.Status -eq 'Running' } | ForEach-Object { $_.Name })
$deleted = 0
$kept = @()
$stopped = $false
$problem = ''
try {
    if ($wasRunning) {
        Stop-Service -Name Spooler -Force -NoWait
        (Get-Service -Name Spooler).WaitForStatus('Stopped', [timespan]::FromSeconds(90))
    }
    $stopped = $true
    foreach ($file in @(Get-SpoolFile)) {
        try {
            Remove-Item -LiteralPath $file.FullName -Force
            $deleted++
        } catch {
            $kept += $file.Name
        }
    }
} catch {
    $problem = $_.Exception.Message
} finally {
    # Whatever happened, the computer must be able to print again. A spooler that is disabled stays off.
    if (-not $disabled) {
        try {
            Start-Service -Name Spooler
            foreach ($name in $dependents) { Start-Service -Name $name -ErrorAction SilentlyContinue }
        } catch {
            $problem = ($problem + ' ' + $_.Exception.Message).Trim()
        }
    }
}

$after = Get-SpoolerService
Write-Output ('Print spooler now: {0}' -f $after.State)
if (-not $disabled -and $after.State -ne 'Running') {
    Write-Output ('Result: THE PRINT SPOOLER IS NOT RUNNING (state {0}) after {1} spool files were deleted: nothing can print. {2}' -f $after.State, $deleted, $problem)
    exit 1
}
if (-not $stopped) {
    Write-Output ('Result: nothing was removed: the print spooler did not stop within 90 seconds, so its files were left alone. It is {0}. {1}' -f $after.State, $problem)
    exit 1
}
$jobsAfter = if ($after.State -eq 'Running') { @(Get-WaitingJob).Count } else { @(Get-SpoolFile | Where-Object { $_.Extension -eq '.SHD' }).Count }
$state = if ($disabled) { 'the print spooler is disabled and was left off' } elseif ($wasRunning) { 'the print spooler is running again' } else { 'the print spooler, which was not running, was started' }
if ($kept.Count -gt 0 -or $jobsAfter -gt 0) {
    Write-Output ('Result: {0} spool files were deleted, but {1} could not be and {2} jobs are still waiting; {3}.' -f $deleted, $kept.Count, $jobsAfter, $state)
    exit 1
}
Write-Output ('Result: the print queue was cleared: {0} ({1}) removed; {2}.' -f (Format-Count $jobsBefore 'waiting job' 'waiting jobs'), (Format-Count $deleted 'spool file' 'spool files'), $state)
exit 0
