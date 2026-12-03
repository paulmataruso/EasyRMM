<#
.SYNOPSIS
Calls off a restart or shutdown that is counting down.

.DESCRIPTION
EasyRMM built-in script win.power.cancel-restart. Changes the computer: a restart or shutdown that was planned
with a delay (by "Restart the computer", "Shut the computer down", shutdown.exe or a program) is called off.
Nothing else is touched. A restart that Windows Update has scheduled for later, and the fact that Windows is
waiting for a restart, are not affected.
Exit code 0: the planned restart or shutdown was called off, or none was planned. Exit code 1: Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

# /a aborts a shutdown that is counting down. It ends with 0 when there was one, and with 1116 when there was none.
$shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
$said = Invoke-Native -File $shutdown -Arguments @('/a')
if ($script:NativeExit -eq 0) {
    Write-Output 'Result: the planned restart or shutdown was called off. The computer stays up.'
    exit 0
}
if ($script:NativeExit -eq 1116) {
    Write-Output 'Result: no restart or shutdown was planned, so there was nothing to call off.'
    exit 0
}
$said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('shutdown: {0}' -f $_.Trim()) }
Write-Output ('Result: Windows did not call the restart or shutdown off (shutdown.exe ended with code {0}). It may still happen.' -f $script:NativeExit)
exit 1
