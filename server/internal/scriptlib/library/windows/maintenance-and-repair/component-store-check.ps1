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
# The scan is asked for on a second thread and waited for no longer than this; it takes minutes, and an hour at most.
$scanSeconds = 3300

# A second place to run the DISM command in: a command that hangs does not hold the script until its run time is up.
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Dism {
    # Runs one DISM cmdlet with its parameters. Returns what it answered, or an object with TimedOut or Failure set.
    param([hashtable]$Parameters, [int]$Seconds)
    $result = [pscustomobject]@{ TimedOut = $false; Failure = ''; Code = ''; Image = $null }
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand('Repair-WindowsImage')
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $result.TimedOut = $true
        return $result
    }
    try {
        $result.Image = @($shell.EndInvoke($pending)) | Select-Object -First 1
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $result.Failure = (([string]$inner.Message) -split "\r?\n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' '
        $result.Code = '0x{0:X8}' -f $inner.HResult
    } finally {
        $shell.Dispose()
    }
    return $result
}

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
$answer = Invoke-Dism @{ Online = $true; ScanHealth = $true } $scanSeconds
if ($answer.TimedOut) {
    Write-Output ('Result: the scan did not end in {0} minutes, so the health of the component store is not known. It was left, and Windows may still be at it; the log is {1}.' -f ($scanSeconds / 60), (Join-Path $env:SystemRoot 'Logs\DISM\dism.log'))
    exit 1
}
$image = $answer.Image
$failure = $answer.Failure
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
