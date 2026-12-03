<#
.SYNOPSIS
Removes a printer from the computer. Its driver and its port are left in place.

.DESCRIPTION
EasyRMM built-in script win.printing.remove-printer. Changes the computer: the printer with exactly the name given
with -Name is removed, with any jobs waiting on it. Its driver and its port stay, and so does every other printer.
No restart is needed. With -WhatIf it only says what it would do.
Exit code 0: the printer was removed (or would be).
Exit code 1: no name was given, there is no printer of that name, or Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name = ''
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

# Windows keeps a small folder of settings for a printer with a newer (type 4) driver, under spool\V4Dirs. When that
# is in use while the printer is removed, Windows marks it to be deleted at the next restart, and until then
# anything that looks for a pending restart finds one. The marks are counted before and after, to say so.
function Get-PendingSpoolDelete {
    $operations = @((Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue).PendingFileRenameOperations)
    @($operations | Where-Object { "$_" -like '*\spool\V4Dirs\*' }).Count
}

$Name = $Name.Trim()
if ($Name -eq '') {
    Write-Output 'Result: nothing was removed: give the printer''s exact name with -Name.'
    exit 1
}

$spooler = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
if ($null -eq $spooler -or $spooler.State -ne 'Running') {
    $state = if ($null -eq $spooler) { 'missing' } else { $spooler.State }
    Write-Output ('Result: nothing was removed: the print spooler is not running (state: {0}), so the printers cannot be reached.' -f $state)
    exit 1
}
if (-not (Get-Command -Name Remove-Printer -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: nothing was removed: this Windows has no print management commands (Remove-Printer).'
    exit 1
}

$printers = @(Get-Printer | Sort-Object -Property Name)
# Compared as text, so that * and ? in a name mean themselves and never match another printer.
$found = @($printers | Where-Object { $_.Name -eq $Name })
if ($found.Count -ne 1) {
    Write-Output ('This computer has no printer called "{0}". Its printers:' -f $Name)
    if ($printers.Count -gt 0) {
        Write-Table ($printers | Select-Object -Property Name, DriverName, PortName)
    } else {
        Write-Output 'None.'
    }
    Write-Output 'A printer that one user connected to for themselves is not among them, and this script cannot remove it.'
    Write-Output ''
    Write-Output ('Result: nothing was removed: there is no printer called "{0}".' -f $Name)
    exit 1
}
$printer = $found[0]
$shared = if ($printer.Shared) { 'as ' + $printer.ShareName } else { 'no' }

Write-Output ('Printer:      {0}' -f $printer.Name)
Write-Output ('Driver:       {0}' -f $printer.DriverName)
Write-Output ('Port:         {0}' -f $printer.PortName)
Write-Output ('Shared:       {0}' -f $shared)
Write-Output ('Jobs waiting: {0}' -f $printer.JobCount)
Write-Output ''
if ($printer.Shared) {
    Write-Output 'This printer is shared: computers that print through this one lose it too.'
    Write-Output ''
}

if (-not $PSCmdlet.ShouldProcess(('the printer {0}' -f $printer.Name), 'remove')) {
    Write-Output ('Result: nothing was changed (dry run): the printer {0} would be removed; its driver and its port would stay.' -f $printer.Name)
    exit 0
}

$marksBefore = Get-PendingSpoolDelete
Remove-Printer -InputObject $printer
# The spooler takes a moment when jobs were waiting.
$deadline = (Get-Date).AddSeconds(30)
do {
    Start-Sleep -Seconds 1
    $left = @(Get-Printer | Where-Object { $_.Name -eq $printer.Name })
} while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)
if ($left.Count -gt 0) {
    Write-Output ('Result: the printer {0} is still there (status {1}): Windows did not remove it.' -f $printer.Name, $left[0].PrinterStatus)
    exit 1
}
$jobs = if ($printer.JobCount -gt 0) { ' Jobs that went with it: {0}.' -f $printer.JobCount } else { '' }
$restart = ''
if ((Get-PendingSpoolDelete) -gt $marksBefore) {
    $restart = ' Windows deletes the last of its settings folder at the next restart and may show a restart as pending until then; the printer is gone now.'
}
Write-Output ('Result: the printer {0} was removed.{1} Its driver ({2}) and its port ({3}) were left on the computer.{4}' -f $printer.Name, $jobs, $printer.DriverName, $printer.PortName, $restart)
exit 0
