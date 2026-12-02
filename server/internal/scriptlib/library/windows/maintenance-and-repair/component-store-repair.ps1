<#
.SYNOPSIS
Repairs the Windows component store, which updates and repairs take their files from.

.DESCRIPTION
EasyRMM built-in script win.repair.component-store-repair. Changes the computer: damaged files in the Windows
component store are replaced (DISM /Online /Cleanup-Image /RestoreHealth). Windows may fetch good copies from Windows
Update or the update server the computer is set to. Nothing else is touched, and a restart is needed only when the
result says so.
Exit code 0: the store is healthy afterwards. Exit code 1: it is still damaged, or the repair could not run.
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
    Write-Output 'Result: the repair could not run: this Windows has no DISM cmdlets.'
    exit 1
}

# What Windows last noted of the store (seconds), then the repair (many minutes). Both answer with a state, not
# with text in the computer's language.
$before = 'not known'
try { $before = [string](Repair-WindowsImage -Online -CheckHealth -ErrorAction Stop).ImageHealthState } catch { $before = 'not known' }

$started = Get-Date
$image = $null
$failure = ''
$code = ''
try {
    $image = Repair-WindowsImage -Online -RestoreHealth -NoRestart -ErrorAction Stop
} catch {
    $failure = (([string]$_.Exception.Message) -split "\r?\n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' '
    $code = '0x{0:X8}' -f $_.Exception.HResult
}
$minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)
$waitsForRestart = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
$restartNeeded = $waitsForRestart -or ($image -and $image.RestartNeeded)

Write-Output '== Component store =='
Write-Pair 'State before' $before
if ($image) { Write-Pair 'State now' $image.ImageHealthState } else { Write-Pair 'State now' 'not known' }
Write-Pair 'Time taken' ('{0} minutes' -f $minutes)
Write-Pair 'Restart needed' $(if ($restartNeeded) { 'yes' } else { 'no' })
Write-Pair 'Log' (Join-Path $env:SystemRoot 'Logs\DISM\dism.log')
Write-Output ''

$restart = if ($restartNeeded) { ' Restart the computer to finish.' } else { '' }
if (-not $image) {
    Write-Output ('Windows refused: {0} ({1})' -f $failure, $code)
    Write-Output 'Where Windows cannot find the files it needs (0x800F081F, 0x800F0906), it could not reach Windows Update or'
    Write-Output 'the update server the computer is set to: the repair takes the good copies from there.'
    Write-Output ''
    Write-Output ('Result: the component store was not repaired: {0}{1}' -f $failure, $restart)
    exit 1
}
if ([string]$image.ImageHealthState -eq 'Healthy') {
    if ($before -eq 'Healthy' -or $before -eq 'not known') {
        Write-Output ('Result: the component store is healthy; the repair ran and found nothing left to repair.{0}' -f $restart)
    } else {
        Write-Output ('Result: the component store was repaired and is healthy now.{0}' -f $restart)
    }
    exit 0
}
Write-Output ('Result: the component store is still damaged ({0}). If it stays so, Windows has to be installed over itself (an in-place upgrade).{1}' -f $image.ImageHealthState, $restart)
exit 1
