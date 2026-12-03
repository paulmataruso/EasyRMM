<#
.SYNOPSIS
Turns hibernation on or off.

.DESCRIPTION
EasyRMM built-in script win.power.set-hibernation. Changes the computer: hibernation is switched on or off, at
once and without a restart. Off removes the hibernation file, which frees its space on the system drive, and
ends fast startup, which needs hibernation. On makes the file again. With -WhatIf it only says what it would do.
Exit code 0: hibernation is as asked (or already was, or would be set). Exit code 1: the computer cannot
hibernate, or Windows did not take the change; the reason Windows gives is shown.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('On', 'Off')]
    [string]$State
)

$ErrorActionPreference = 'Stop'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Get-Number {
    # A number from the registry, or nothing when the value is not there.
    param([string]$Key, [string]$Name)
    $item = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
    if ($null -ne $item -and $null -ne $item.PSObject.Properties[$Name]) { return [int]$item.$Name }
    $null
}

function Get-HibernationFile {
    Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Filter 'hiberfil.sys' -Force -File -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Test-Hibernation {
    # Whether hibernation is on: Windows' own switch, its default where the switch was never touched, and
    # otherwise whether there is a hibernation file.
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
    $enabled = Get-Number -Key $key -Name 'HibernateEnabled'
    if ($null -eq $enabled) { $enabled = Get-Number -Key $key -Name 'HibernateEnabledDefault' }
    if ($null -ne $enabled) { return ($enabled -eq 1) }
    $null -ne (Get-HibernationFile)
}

function Format-File {
    param($File)
    if ($null -eq $File) { return 'none' }
    '{0} GB' -f [math]::Round($File.Length / 1GB, 1)
}

if (-not $State) {
    Write-Output 'Result: no state was given. Give -State and On or Off.'
    exit 1
}

$wanted = $State -eq 'On'
$before = Test-Hibernation
$fileBefore = Get-HibernationFile
$fastSetting = (Get-Number -Key 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name 'HiberbootEnabled') -eq 1

Write-Output ('Hibernation before:   {0}' -f $(if ($before) { 'on' } else { 'off' }))
Write-Output ('Hibernation file:     {0}' -f (Format-File $fileBefore))
Write-Output ('Fast startup setting: {0}' -f $(if ($fastSetting) { 'on' } else { 'off' }))

if ($before -eq $wanted) {
    Write-Output ''
    Write-Output ('Result: hibernation was already {0}. Nothing was changed.' -f $State.ToLower())
    exit 0
}

if (-not $PSCmdlet.ShouldProcess('hibernation', ('turn {0}' -f $State.ToLower()))) {
    Write-Output ''
    Write-Output ('Result: nothing was changed (dry run). Hibernation would be turned {0}.' -f $State.ToLower())
    exit 0
}

# powercfg's own words for on and off are not translated; what it answers is, and is shown as it comes.
$powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$said = Invoke-Native -File $powercfg -Arguments @('/hibernate', $State.ToLower())
$after = Test-Hibernation
$fileAfter = Get-HibernationFile
Write-Output ('Hibernation now:      {0}' -f $(if ($after) { 'on' } else { 'off' }))
Write-Output ('Hibernation file now: {0}' -f (Format-File $fileAfter))
Write-Output ''

if ($script:NativeExit -ne 0 -or $after -ne $wanted) {
    $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('powercfg: {0}' -f $_.Trim()) }
    if ($wanted) {
        Write-Output ('Result: hibernation was not turned on (powercfg ended with code {0}). This computer cannot hibernate as it is set up: powercfg gives the reason above.' -f $script:NativeExit)
    } else {
        Write-Output ('Result: hibernation was not turned off (powercfg ended with code {0}).' -f $script:NativeExit)
    }
    exit 1
}
if ($wanted) {
    $fast = if ($fastSetting) { 'Fast startup, which is switched on, works again from the next shutdown.' } else { 'Fast startup stays off: it has its own switch.' }
    Write-Output ('Result: hibernation was turned on; its file takes {0} on the system drive. {1}' -f (Format-File $fileAfter), $fast)
} else {
    $freed = if ($null -ne $fileBefore) { 'its file is gone, which frees {0} on the system drive' -f (Format-File $fileBefore) } else { 'there was no hibernation file' }
    Write-Output ('Result: hibernation was turned off; {0}. Fast startup needs hibernation and no longer works either.' -f $freed)
}
exit 0
