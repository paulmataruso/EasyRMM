<#
.SYNOPSIS
Lists every sign that Windows waits for a restart, and fails when one of them is set.

.DESCRIPTION
EasyRMM built-in script win.system.pending-restart-check. Read-only.
Looks at component servicing, Windows Update, a computer rename, a domain join, and the file operations that wait
for the next start. Waiting file operations are counted but do not fail the check by themselves: installers and
running programs leave them behind all the time.
Exit code 0: nothing waits for a restart. Exit code 1: servicing, Windows Update, a rename or a domain join does.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-RegistryValue {
    param([string]$Path, [string]$Name)
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $key) { return }
    $value = $key.GetValue($Name, $null)
    if ($null -ne $value) { $value }
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

$rows = @()

# Component servicing: a package (a cumulative update, a Windows feature) is installed but not yet in use.
$servicing = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
$found = @('RebootPending', 'RebootInProgress' | Where-Object { Test-Path -LiteralPath (Join-Path $servicing $_) })
$rows += [pscustomobject]@{
    Signal  = 'Component servicing'
    Waiting = if ($found.Count -gt 0) { 'yes' } else { 'no' }
    Detail  = if ($found.Count -gt 0) { 'key ' + ($found -join ', ') } else { '' }
}

# Windows Update: its own flag, and what the update agent answers when asked.
$flag = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
$agent = $null
try {
    $agent = [bool](New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired
} catch {
    $agent = $null
}
$detail = @()
if ($flag) { $detail += 'key RebootRequired' }
if ($agent) { $detail += 'the update agent says so' }
if ($null -eq $agent) { $detail += 'the update agent could not be asked' }
$rows += [pscustomobject]@{
    Signal  = 'Windows Update'
    Waiting = if ($flag -or $agent) { 'yes' } else { 'no' }
    Detail  = $detail -join '; '
}

# A rename: the name Windows will have after the restart differs from the one it runs with.
$names = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName'
$tcpip = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
$activeName = Get-RegistryValue (Join-Path $names 'ActiveComputerName') 'ComputerName'
$nextName = Get-RegistryValue (Join-Path $names 'ComputerName') 'ComputerName'
$activeHost = Get-RegistryValue $tcpip 'Hostname'
$nextHost = Get-RegistryValue $tcpip 'NV Hostname'
$renamed = ($activeName -and $nextName -and $activeName -ne $nextName) -or ($activeHost -and $nextHost -and $activeHost -ne $nextHost)
$rows += [pscustomobject]@{
    Signal  = 'Computer rename'
    Waiting = if ($renamed) { 'yes' } else { 'no' }
    Detail  = if ($renamed) { 'from {0} to {1}' -f $activeName, $(if ($activeName -ne $nextName) { $nextName } else { $nextHost }) } else { '' }
}

# A domain join (or leave) that Netlogon finishes at the next start.
$netlogon = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon' -ErrorAction SilentlyContinue
$join = @()
if ($null -ne $netlogon) {
    $join = @($netlogon.GetValueNames() | Where-Object { $_ -eq 'JoinDomain' -or $_ -eq 'AvoidSpnSet' })
}
$rows += [pscustomobject]@{
    Signal  = 'Domain join'
    Waiting = if ($join.Count -gt 0) { 'yes' } else { 'no' }
    Detail  = if ($join.Count -gt 0) { 'value ' + ($join -join ', ') } else { '' }
}

# Files to rename or delete at the next start. The list is pairs: the file, and its new name (empty: delete it).
$sources = @()
foreach ($name in 'PendingFileRenameOperations', 'PendingFileRenameOperations2') {
    $entries = @(Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' $name)
    for ($i = 0; $i -lt $entries.Count; $i += 2) {
        if ($entries[$i]) { $sources += ($entries[$i] -replace '^\\\?\?\\', '') }
    }
}
$rows += [pscustomobject]@{
    Signal  = 'File operations at the next start'
    Waiting = $sources.Count
    Detail  = 'counted only: they do not fail the check'
}

$waiting = @($rows | Where-Object { $_.Waiting -eq 'yes' })

Write-Output '== Signs that Windows waits for a restart =='
Write-Table $rows
Write-Output ''
if ($sources.Count -gt 0) {
    Write-Output '== Files waiting for the next start =='
    $sources | Select-Object -First 10 | ForEach-Object { Write-Output (ConvertTo-Ascii $_) }
    if ($sources.Count -gt 10) { Write-Output ('... and {0} more.' -f ($sources.Count - 10)) }
    Write-Output ''
}

$files = if ($sources.Count -gt 0) { ' File operations waiting for the next start: {0}, which alone is normal.' -f $sources.Count } else { '' }
if ($waiting.Count -gt 0) {
    $reasons = @($waiting | ForEach-Object { if ($_.Signal -like 'Windows*') { $_.Signal } else { $_.Signal.ToLowerInvariant() } })
    Write-Output ('Result: Windows waits for a restart: {0}.{1}' -f ($reasons -join ', '), $files)
    exit 1
}
Write-Output ('Result: Windows does not wait for a restart.{0}' -f $files)
exit 0
