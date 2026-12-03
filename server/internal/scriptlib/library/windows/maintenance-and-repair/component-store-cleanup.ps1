<#
.SYNOPSIS
Cleans up the Windows component store: removes the versions of components that newer updates have replaced.

.DESCRIPTION
EasyRMM built-in script win.repair.component-store-cleanup. Changes the computer: components in the Windows
component store (WinSxS) that newer updates have replaced are removed (DISM /Online /Cleanup-Image
/StartComponentCleanup, without /ResetBase). Updates that were replaced can then no longer be uninstalled. Nothing
else is touched and no restart is made.
Exit code 0: the store was cleaned up. Exit code 1: Windows refused, or the clean-up could not run.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# Runs a program with a time limit, and returns what it printed. Sets $script:NativeExit, or $script:TimedOut when
# the limit passed first (the program is then left running).
function Invoke-Bounded {
    param([string]$File, [string[]]$Arguments, [int]$Seconds)
    $script:TimedOut = $false
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $File
    $info.Arguments = ($Arguments -join ' ')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    # DISM writes in the computer's OEM code page.
    $oem = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::InstalledUICulture.TextInfo.OEMCodePage)
    $info.StandardOutputEncoding = $oem
    $info.StandardErrorEncoding = $oem
    $process = [System.Diagnostics.Process]::Start($info)
    $out = $process.StandardOutput.ReadToEndAsync()
    $err = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(1000 * $Seconds)) {
        $script:TimedOut = $true
        $script:NativeExit = $null
        return @()
    }
    $process.WaitForExit()
    $script:NativeExit = $process.ExitCode
    @(($out.Result + "`n" + $err.Result) -split '\r?\n')
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# Windows does not service its store while an update or a repair waits for a restart.
if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
    Write-Output 'Windows is waiting for a restart to finish installing updates or an earlier repair.'
    Write-Output ''
    Write-Output 'Result: the clean-up could not run: restart the computer first, then run it again.'
    exit 1
}

# A 32-bit PowerShell on 64-bit Windows is shown the 32-bit System32, whose DISM cannot service 64-bit Windows.
$system32 = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
$dism = Join-Path $env:SystemRoot (Join-Path $system32 'Dism.exe')
$driveName = $env:SystemDrive.Substring(0, 1)
$freeBefore = [System.IO.DriveInfo]::new($driveName).AvailableFreeSpace
$started = Get-Date

# The clean-up takes minutes, rarely an hour; it is waited for no longer than this (the script may run two hours).
$limitMinutes = 110
$said = @(Invoke-Bounded $dism @('/Online', '/Cleanup-Image', '/StartComponentCleanup', '/NoRestart') (60 * $limitMinutes))
$exitCode = $script:NativeExit
if ($script:TimedOut) {
    Write-Output ('Result: the clean-up did not end in {0} minutes. DISM was left running and may finish by itself: its log is {1}.' -f $limitMinutes, (Join-Path $env:SystemRoot 'Logs\DISM\dism.log'))
    exit 1
}

$minutes = [math]::Round(((Get-Date) - $started).TotalMinutes)
$freeAfter = [System.IO.DriveInfo]::new($driveName).AvailableFreeSpace

Write-Output '== What DISM said =='
# Without the lines that only draw the progress bar.
$lines = @($said | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '%' })
if ($lines.Count -gt 0) { $lines | ForEach-Object { Write-Output $_ } } else { Write-Output '(nothing)' }
Write-Output ''

Write-Output '== Outcome =='
Write-Pair 'Exit code of DISM' $exitCode
Write-Pair 'Time taken' ('{0} minutes' -f $minutes)
Write-Pair ('Free on {0} before' -f $env:SystemDrive) (Format-Size $freeBefore)
Write-Pair ('Free on {0} now' -f $env:SystemDrive) (Format-Size $freeAfter)
Write-Pair 'Log' (Join-Path $env:SystemRoot 'Logs\DISM\dism.log')
Write-Output ''

$gained = $freeAfter - $freeBefore
$gainedText = if ($gained -gt 1MB) { '{0} more is free on {1}' -f (Format-Size $gained), $env:SystemDrive } else { 'the free space on {0} did not grow, so there was little or nothing to remove' -f $env:SystemDrive }
# 3010 is Windows' code for "done, and a restart is needed".
if ($exitCode -eq 0) {
    Write-Output ('Result: the component store was cleaned up; {0}.' -f $gainedText)
    exit 0
}
if ($exitCode -eq 3010) {
    Write-Output ('Result: the component store was cleaned up; {0}. Restart the computer to finish.' -f $gainedText)
    exit 0
}
Write-Output ('Result: the component store was not cleaned up: DISM ended with code {0} (0x{0:X8}). What it said is above.' -f $exitCode)
exit 1
