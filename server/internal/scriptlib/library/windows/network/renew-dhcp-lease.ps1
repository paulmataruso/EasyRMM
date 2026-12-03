<#
.SYNOPSIS
Renews the DHCP lease of every connected adapter that gets its IPv4 address from DHCP, without releasing it.

.DESCRIPTION
EasyRMM built-in script win.network.renew-dhcp-lease. Changes the computer: each connected adapter that uses DHCP
asks its DHCP server to renew the lease of its IPv4 address. The address is never released first, so the computer
keeps it if the server does not answer. Nothing else is touched, and no restart is needed.
Exit code 0: every lease was renewed, or no connected adapter uses DHCP. Exit code 1: a lease was not renewed.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-10} {1}' -f ($Name + ':'), $Value)
}

# An adapter's lease as one line: address, server, and when the lease was given and ends.
function Get-LeaseText {
    param($Setting)
    if (-not $Setting) { return 'unknown' }
    $address = @($Setting.IPAddress | Where-Object { $_ -match '^(\d{1,3}\.){3}\d{1,3}$' }) -join ', '
    if (-not $address) { $address = 'no address' }
    $server = if ($Setting.DHCPServer) { $Setting.DHCPServer } else { 'unknown' }
    $from = if ($Setting.DHCPLeaseObtained) { $Setting.DHCPLeaseObtained.ToString('yyyy-MM-dd HH:mm:ss') } else { 'unknown' }
    $to = if ($Setting.DHCPLeaseExpires) { $Setting.DHCPLeaseExpires.ToString('yyyy-MM-dd HH:mm:ss') } else { 'unknown' }
    '{0} from server {1}, lease given {2}, ends {3}' -f $address, $server, $from, $to
}

# What Windows answers to the request, by its number: the text of it is not in every language.
function Get-RenewProblem {
    param([int]$Code)
    switch ($Code) {
        82 { 'the lease could not be renewed: the DHCP server did not answer or refused' }
        84 { 'TCP/IP is not enabled on the adapter' }
        91 { 'access was denied' }
        98 { 'not every lease could be renewed' }
        100 { 'DHCP is not enabled on the adapter' }
        default { 'Windows answered with code {0}' -f $Code }
    }
}

$connected = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Sort-Object -Property InterfaceIndex)
$settings = @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True AND DHCPEnabled = True')
$targets = @(foreach ($adapter in $connected) {
        $setting = $settings | Where-Object { $_.InterfaceIndex -eq $adapter.InterfaceIndex } | Select-Object -First 1
        if ($setting) { [pscustomobject]@{ Name = $adapter.Name; Setting = $setting } }
    })
if ($targets.Count -eq 0) {
    Write-Output 'Result: no connected adapter gets its address from DHCP, so there is no lease to renew.'
    exit 0
}

$renewed = @()
$failed = @()
$needsRestart = $false
foreach ($target in $targets) {
    Write-Output ('== {0} ==' -f $target.Name)
    Write-Pair 'Before' (Get-LeaseText $target.Setting)
    $code = -1
    $problem = ''
    try {
        $answer = Invoke-CimMethod -InputObject $target.Setting -MethodName RenewDHCPLease -OperationTimeoutSec 180
        $code = [int]$answer.ReturnValue
    } catch {
        $problem = 'Windows could not be asked ({0})' -f $_.Exception.GetBaseException().GetType().Name
    }
    $after = Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter ('Index = {0}' -f [int]$target.Setting.Index)
    Write-Pair 'After' (Get-LeaseText $after)
    if ($code -eq 0 -or $code -eq 1) {
        if ($code -eq 1) { $needsRestart = $true }
        Write-Pair 'Renewed' 'yes'
        $renewed += $target.Name
    } else {
        if (-not $problem) { $problem = Get-RenewProblem $code }
        Write-Pair 'Renewed' ('NO: {0}' -f $problem)
        $failed += $target.Name
    }
    Write-Output ''
}

$restart = if ($needsRestart) { ' Windows says a restart is needed for it to take effect.' } else { '' }
if ($failed.Count -gt 0) {
    $done = if ($renewed.Count -gt 0) { '; renewed on {0}' -f ($renewed -join ', ') } else { '' }
    Write-Output ('Result: the DHCP lease was NOT renewed on {0}{1}. The address is kept until its lease ends.{2}' -f ($failed -join ', '), $done, $restart)
    exit 1
}
Write-Output ('Result: the DHCP lease was renewed on {0}.{1}' -f ($renewed -join ', '), $restart)
exit 0
