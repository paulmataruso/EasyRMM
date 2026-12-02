<#
.SYNOPSIS
Checks the health of the Windows component store, which updates and repairs take their files from.

.DESCRIPTION
EasyRMM built-in script win.repair.component-store-check. A check: it reads the whole store and changes nothing but
Windows' own note of what it found.
Exit code 0: the store is healthy. Exit code 1: the store is damaged (repairable or not), or the check could not run.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

if (-not (Get-Command -Name Repair-WindowsImage -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: the check could not run: this Windows has no DISM cmdlets.'
    exit 1
}

# The scan (DISM /Online /Cleanup-Image /ScanHealth) answers with a state, not with text in the computer's language.
$started = Get-Date
$image = $null
$failure = ''
try {
    $image = Repair-WindowsImage -Online -ScanHealth -ErrorAction Stop
} catch {
    $failure = (([string]$_.Exception.Message) -split "\r?\n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' '
}
$minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)
$waitsForRestart = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'

Write-Output '== Component store =='
if ($image) { Write-Pair 'State' $image.ImageHealthState } else { Write-Pair 'State' 'not known' }
Write-Pair 'Time taken' ('{0} minutes' -f $minutes)
Write-Pair 'Waits for restart' $(if ($waitsForRestart) { 'yes' } else { 'no' })
Write-Pair 'Log' (Join-Path $env:SystemRoot 'Logs\DISM\dism.log')
Write-Output ''

if (-not $image) {
    $hint = if ($waitsForRestart) { ' Windows is waiting for a restart to finish updates: restart first.' } else { '' }
    Write-Output ('Result: the check could not run: {0}{1}' -f $failure, $hint)
    exit 1
}
switch ([string]$image.ImageHealthState) {
    'Healthy' {
        Write-Output 'Result: the component store is healthy.'
        exit 0
    }
    'Repairable' {
        Write-Output 'Result: the component store is damaged and can be repaired: run "Repair the component store".'
        exit 1
    }
    'NonRepairable' {
        Write-Output 'Result: the component store is damaged beyond repair: Windows has to be installed over itself (an in-place upgrade) or reinstalled.'
        exit 1
    }
    default {
        Write-Output ('Result: the component store is in a state this script does not know: {0}.' -f $image.ImageHealthState)
        exit 1
    }
}
