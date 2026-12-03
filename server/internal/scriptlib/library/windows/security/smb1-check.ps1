<#
.SYNOPSIS
Shows whether the outdated SMB 1 file sharing protocol is enabled, as server or as client, and fails when it is.

.DESCRIPTION
EasyRMM built-in script win.security.smb1-check. Read-only.
Exit code 0: SMB 1 is off, as server and as client. Exit code 1: SMB 1 is enabled.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function New-Row {
    param([string]$Item, [string]$State, [string]$Finding)
    [pscustomobject]@{ Item = $Item; State = $State; Finding = $Finding }
}

# SMB 1 is two drivers: srv is the server's part, mrxsmb10 the client's. Where the Windows feature is removed, as
# on a new installation, the drivers are not there at all.
$serverDriver = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name = 'srv'"
$clientDriver = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name = 'mrxsmb10'"

$serverConfig = $null
try { $serverConfig = Get-SmbServerConfiguration -ErrorAction Stop } catch { $serverConfig = $null }
$clientConfig = $null
try { $clientConfig = Get-SmbClientConfiguration -ErrorAction Stop } catch { $clientConfig = $null }

$rows = New-Object System.Collections.Generic.List[object]

# --- SMB 1 as server ---
$serverOn = $false
if ($null -ne $serverConfig) {
    $serverOn = [bool]$serverConfig.EnableSMB1Protocol
    $state = if ($serverOn) { 'ENABLED' } elseif ($null -eq $serverDriver) { 'off (not installed)' } else { 'off (installed, but disabled)' }
} else {
    # The Server service does not answer (it is stopped or disabled); the setting it would start with is in the registry.
    $parameters = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' -ErrorAction SilentlyContinue
    $value = if ($null -ne $parameters) { $parameters.GetValue('SMB1', $null) } else { $null }
    $serverOn = $null -ne $serverDriver -and $serverDriver.StartMode -ne 'Disabled' -and ($null -eq $value -or [int]$value -ne 0)
    $state = if ($serverOn) { 'ENABLED in the settings (the Server service is not running now)' } elseif ($null -eq $serverDriver) { 'off (not installed)' } else { 'off (installed, but disabled)' }
}
$rows.Add((New-Row 'SMB 1 server (others reach this computer''s shares)' $state $(if ($serverOn) { 'FINDING' } else { 'ok' })))

# --- SMB 1 as client ---
$clientOn = $null -ne $clientDriver -and $clientDriver.StartMode -ne 'Disabled'
$state = if ($clientOn) { 'ENABLED' } elseif ($null -eq $clientDriver) { 'off (not installed)' } else { 'off (installed, but disabled)' }
$rows.Add((New-Row 'SMB 1 client (this computer reaches other shares)' $state $(if ($clientOn) { 'FINDING' } else { 'ok' })))

# --- Information ---
if ($null -ne $serverConfig) {
    $rows.Add((New-Row 'SMB 2 and 3 server' $(if ($serverConfig.EnableSMB2Protocol) { 'on' } else { 'OFF' }) 'info'))
    $rows.Add((New-Row 'Signing required, as server' $(if ($serverConfig.RequireSecuritySignature) { 'yes' } else { 'no' }) 'info'))
} else {
    $rows.Add((New-Row 'SMB 2 and 3 server' 'not read: the Server service does not answer' 'info'))
}
if ($null -ne $clientConfig) {
    $rows.Add((New-Row 'Signing required, as client' $(if ($clientConfig.RequireSecuritySignature) { 'yes' } else { 'no' }) 'info'))
}

# Who uses SMB 1 right now: what has to move to a newer version before SMB 1 can be switched off.
$sessions = @(Get-SmbSession -ErrorAction SilentlyContinue | Where-Object { [string]$_.Dialect -like '1.*' })
$connections = @(Get-SmbConnection -ErrorAction SilentlyContinue | Where-Object { [string]$_.Dialect -like '1.*' })
$from = @($sessions | ForEach-Object { [string]$_.ClientComputerName } | Sort-Object -Unique | Select-Object -First 5) -join ', '
$to = @($connections | ForEach-Object { [string]$_.ServerName } | Sort-Object -Unique | Select-Object -First 5) -join ', '
$rows.Add((New-Row 'In use now: SMB 1 sessions to this computer' $(if ($sessions.Count -gt 0) { '{0} (from {1})' -f $sessions.Count, $from } else { 'none' }) 'info'))
$rows.Add((New-Row 'In use now: SMB 1 connections from this computer' $(if ($connections.Count -gt 0) { '{0} (to {1})' -f $connections.Count, $to } else { 'none' }) 'info'))

Write-Output '== SMB 1 =='
Write-Table $rows
Write-Output ''

if ($serverOn -or $clientOn) {
    $parts = @()
    if ($serverOn) { $parts += 'server' }
    if ($clientOn) { $parts += 'client' }
    Write-Output ('Result: SMB 1 is ENABLED as {0}. It has no protection against tampering or eavesdropping and known holes that worms use; switch it off unless an old device needs it.' -f ($parts -join ' and '))
    exit 1
}
Write-Output 'Result: SMB 1 is off, as server and as client.'
exit 0
