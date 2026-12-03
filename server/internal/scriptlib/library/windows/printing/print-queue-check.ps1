<#
.SYNOPSIS
Lists the print jobs waiting on every printer of the computer and fails when one is in error or has waited too long.

.DESCRIPTION
EasyRMM built-in script win.printing.print-queue-check. Read-only.
Exit code 0: no job is in error and none has waited longer than -MaxAgeMinutes; also when the computer has no
printer, or its print spooler is turned off on purpose.
Exit code 1: a job is in error or older than -MaxAgeMinutes, or the print spooler should be running and is not.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 10080)]
    [int]$MaxAgeMinutes = 30
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-Span {
    param([timespan]$Span)
    if ($Span.TotalMinutes -lt 1) { return 'under a minute' }
    if ($Span.TotalHours -lt 1) { return '{0} min' -f [int][math]::Floor($Span.TotalMinutes) }
    if ($Span.TotalDays -lt 1) { return '{0} h {1} min' -f $Span.Hours, $Span.Minutes }
    '{0} d {1} h' -f $Span.Days, $Span.Hours
}

$spooler = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
if ($null -eq $spooler) {
    Write-Output 'Result: this computer has no print spooler, so there is no print queue to check.'
    exit 0
}
if ($spooler.State -ne 'Running') {
    # A spooler that is turned off is a choice (a server that must not print). One that should start by itself
    # and is not running is a fault: nothing prints.
    if ($spooler.StartMode -eq 'Auto') {
        Write-Output ('Result: the print spooler is not running (state {0}) although it is set to start automatically: nothing can print. Start it with the script "Restart the print spooler".' -f $spooler.State)
        exit 1
    }
    Write-Output ('Result: the print spooler is turned off on this computer (state {0}, start type {1}), so there is no print queue to check.' -f $spooler.State, $spooler.StartMode)
    exit 0
}
if (-not (Get-Command -Name Get-PrintJob -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: this Windows has no print management commands (Get-PrintJob), so the print queue cannot be checked.'
    exit 0
}

$printers = @(Get-Printer | Sort-Object -Property Name)
if ($printers.Count -eq 0) {
    Write-Output 'Result: this computer has no printer, so there is no print queue to check.'
    exit 0
}

# The flags of a job's status that mean it is stuck: error (0x2), printer offline (0x20), out of paper (0x40),
# blocked (0x200), waiting for someone at the printer (0x400). They are numbers, the same in every language.
$stuckFlags = 0x2 -bor 0x20 -bor 0x40 -bor 0x200 -bor 0x400
$now = Get-Date
$unreadable = @()
$jobs = @(foreach ($printer in $printers) {
    try {
        $found = @(Get-PrintJob -PrinterName $printer.Name)
    } catch {
        $unreadable += $printer.Name
        continue
    }
    foreach ($job in $found) {
        $age = $now - $job.SubmittedTime
        $stuck = ([int]$job.JobStatus -band $stuckFlags) -ne 0
        $old = $age.TotalMinutes -gt $MaxAgeMinutes
        $document = "$($job.DocumentName)"
        if ($document.Length -gt 60) { $document = $document.Substring(0, 57) + '...' }
        $verdict = 'ok'
        if ($stuck -and $old) { $verdict = 'IN ERROR, TOO OLD' } elseif ($stuck) { $verdict = 'IN ERROR' } elseif ($old) { $verdict = 'TOO OLD' }
        [pscustomobject]@{
            Printer   = $printer.Name
            Job       = $job.Id
            Document  = $document
            User      = $job.UserName
            'Size KB' = [math]::Ceiling($job.Size / 1KB)
            Pages     = $job.TotalPages
            Status    = "$($job.JobStatus)"
            Submitted = $job.SubmittedTime.ToString('yyyy-MM-dd HH:mm')
            Waiting   = Format-Span $age
            Check     = $verdict
            Minutes   = $age.TotalMinutes
        }
    }
})

Write-Output ('== Print jobs waiting (printers checked: {0}) ==' -f $printers.Count)
if ($jobs.Count -eq 0) {
    Write-Output 'None.'
} else {
    $limit = 200
    Write-Table ($jobs | Sort-Object -Property Minutes -Descending | Select-Object -First $limit -Property Printer, Job, Document, User, 'Size KB', Pages, Status, Submitted, Waiting, Check)
    if ($jobs.Count -gt $limit) { Write-Output ('... and {0} more jobs; the {1} that have waited longest are shown.' -f ($jobs.Count - $limit), $limit) }
}
$paused = @($printers | Where-Object { "$($_.PrinterStatus)" -eq 'Paused' -and $_.JobCount -gt 0 })
if ($paused.Count -gt 0) { Write-Output ('Paused, with jobs waiting: {0}. A paused printer prints nothing until someone resumes it.' -f (($paused | ForEach-Object { $_.Name }) -join ', ')) }
if ($unreadable.Count -gt 0) { Write-Output ('The queue of these printers could not be read: {0}.' -f ($unreadable -join ', ')) }
Write-Output 'Jobs sent to a printer on a print server wait in that server''s queue: run this check there.'
Write-Output ''

$stuck = @($jobs | Where-Object { $_.Check -like '*IN ERROR*' })
$old = @($jobs | Where-Object { $_.Check -like '*TOO OLD*' })
$waiting = if ($jobs.Count -eq 1) { '1 print job waiting' } else { '{0} print jobs waiting' -f $jobs.Count }
if ($stuck.Count -gt 0 -or $old.Count -gt 0) {
    $oldest = $jobs | Sort-Object -Property Minutes -Descending | Select-Object -First 1
    Write-Output ('Result: {0}: {1} in error, {2} older than the limit of {3} min; the oldest has waited {4}, on {5}.' -f $waiting, $stuck.Count, $old.Count, $MaxAgeMinutes, $oldest.Waiting, $oldest.Printer)
    exit 1
}
if ($jobs.Count -eq 0) {
    Write-Output ('Result: no print job is waiting (printers checked: {0}).' -f $printers.Count)
} else {
    Write-Output ('Result: {0}, none in error and none older than the limit of {1} min.' -f $waiting, $MaxAgeMinutes)
}
exit 0
