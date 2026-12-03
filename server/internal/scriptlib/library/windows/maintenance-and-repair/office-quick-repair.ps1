<#
.SYNOPSIS
Runs a quick repair of Microsoft 365 Apps (Click-to-Run Office), without a window and without asking.

.DESCRIPTION
EasyRMM built-in script win.repair.office-quick-repair. Changes the computer: Office's own quick repair is run, which
checks the installed Office files and replaces damaged ones from what is on the computer. Documents, settings and
the licence stay as they are; nothing else is touched and no restart is made. It refuses while Office programs are
open, unless -CloseApps, which closes them: work that is not saved is lost. With -WhatIf it only says what it would
do.
Exit code 0: the repair finished (or would run), or this computer has no Click-to-Run Office. Exit code 1: Office
programs are open, or the repair did not run or ended with an error.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$CloseApps
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# Click-to-Run keeps what it installed here; Office installed from an MSI package does not have this key and
# is repaired another way.
$configuration = $null
foreach ($key in 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\ClickToRun\Configuration') {
    $found = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
    if ($found -and $found.ProductReleaseIds) {
        $configuration = $found
        break
    }
}
if (-not $configuration) {
    Write-Output 'Result: no Click-to-Run Office (Microsoft 365 Apps) is installed on this computer; there is nothing to repair.'
    exit 0
}

# What the repair is told comes from Office's own record. It is checked before it is handed on: a platform and a
# language tag look like x64 and en-us, and nothing else is passed.
$platform = [string]$configuration.Platform
$culture = [string]$configuration.ClientCulture
if ($platform -notin 'x86', 'x64', 'arm64') {
    Write-Output ('Result: the repair did not run: Office records a platform this script does not know ({0}).' -f $platform)
    exit 1
}
if ($culture -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,3}$') {
    Write-Output ('Result: the repair did not run: Office records a language this script cannot read ({0}).' -f $culture)
    exit 1
}
$program = $null
foreach ($folder in @([string]$configuration.ClientFolder, (Join-Path $env:CommonProgramFiles 'Microsoft Shared\ClickToRun'))) {
    if ($folder -and (Test-Path -LiteralPath (Join-Path $folder 'OfficeClickToRun.exe'))) {
        $program = Join-Path $folder 'OfficeClickToRun.exe'
        break
    }
}

Write-Output '== Microsoft 365 Apps =='
Write-Pair 'Products' $configuration.ProductReleaseIds
Write-Pair 'Version' $configuration.VersionToReport
Write-Pair 'Platform' $platform
Write-Pair 'Language' $culture
Write-Pair 'Repair program' $(if ($program) { $program } else { 'not found' })

# Office programs that are open: the repair cannot replace files they use.
$names = 'WINWORD', 'EXCEL', 'POWERPNT', 'OUTLOOK', 'ONENOTE', 'MSACCESS', 'MSPUB', 'VISIO', 'WINPROJ', 'lync'
$open = @(Get-Process -Name $names -ErrorAction SilentlyContinue | Group-Object -Property ProcessName | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Count })
Write-Pair 'Open now' $(if ($open.Count -gt 0) { $open -join ', ' } else { 'no Office program' })
Write-Output ''

if (-not $program) {
    Write-Output 'Result: the repair did not run: OfficeClickToRun.exe was not found where Office says it is.'
    exit 1
}
if ($open.Count -gt 0 -and -not $CloseApps) {
    Write-Output ('Result: the repair did not run: Office programs are open ({0}). Have them closed, or run this with -CloseApps, which closes them without saving.' -f ($open -join ', '))
    exit 1
}

$arguments = @('scenario=Repair', ('platform={0}' -f $platform), ('culture={0}' -f $culture), 'RepairType=QuickRepair', 'DisplayLevel=False')
if ($CloseApps) { $arguments += 'forceappshutdown=True' }
$what = if ($CloseApps -and $open.Count -gt 0) { 'close the open Office programs and run a quick repair' } else { 'run a quick repair' }
if (-not $PSCmdlet.ShouldProcess('Microsoft 365 Apps', $what)) {
    Write-Output ('Result: nothing was changed (dry run). It would {0}: OfficeClickToRun.exe {1}' -f $what, ($arguments -join ' '))
    exit 0
}

$started = Get-Date
$exitCode = $null
$timedOut = $false
$limitMinutes = 55
$failure = ''
try {
    $process = Start-Process -FilePath $program -ArgumentList $arguments -PassThru -WindowStyle Hidden -ErrorAction Stop
    # Waited for no longer than this, so that the run reports instead of being cut off at its time limit.
    if ($process.WaitForExit($limitMinutes * 60 * 1000)) {
        $exitCode = $process.ExitCode
    } else {
        $timedOut = $true
    }
} catch {
    $failure = (([string]$_.Exception.Message) -split "\r?\n")[0].Trim()
}
$minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)

Write-Output '== Outcome =='
Write-Pair 'Time taken' ('{0} minutes' -f $minutes)
Write-Pair 'Exit code' $(if ($null -ne $exitCode) { $exitCode } else { 'none' })
Write-Output ''
if ($timedOut) {
    Write-Output ('Result: the repair did not finish in {0} minutes. It was left running and may finish by itself; run this again later to be sure.' -f $limitMinutes)
    exit 1
}
if ($failure) {
    Write-Output ('Result: the repair did not run: {0}' -f $failure)
    exit 1
}
if ($exitCode -ne 0) {
    Write-Output ('Result: the quick repair ended with an error (code {0}). Office''s own logs are in the Windows temp folder.' -f $exitCode)
    exit 1
}
Write-Output ('Result: the quick repair of Microsoft 365 Apps finished without an error, in {0} minutes.' -f $minutes)
exit 0
