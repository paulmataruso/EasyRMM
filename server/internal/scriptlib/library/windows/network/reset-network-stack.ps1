<#
.SYNOPSIS
Resets the Winsock catalog and the TCP/IP settings to Windows' defaults: the last resort for a broken network stack.

.DESCRIPTION
EasyRMM built-in script win.network.reset-network-stack. Changes the computer: the Winsock catalog and the IPv4 and
IPv6 settings are put back to Windows' defaults (netsh winsock reset, netsh interface ipv4 reset, netsh interface
ipv6 reset). It takes effect after a restart, which this script does not do. A reset discards addresses, gateways
and DNS servers that were set by hand, so the script lists them and refuses, unless -Force is given.
With -WhatIf it only says what it would do.
Exit code 0: the reset was done (or would be). Exit code 1: it was refused, or netsh reported a failure.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

# With -WhatIf, loading a module would announce the aliases it makes: load what is used first, with the preference off.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name NetAdapter, NetTCPIP
    $WhatIfPreference = $true
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

# The DNS servers an interface was given by hand, as the registry holds them; empty when they come from DHCP.
function Get-ManualDns {
    param([string]$Stack, [string]$InterfaceGuid)
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\{0}\Parameters\Interfaces\{1}' -f $Stack, $InterfaceGuid
    $value = (Get-ItemProperty -LiteralPath $path -Name NameServer -ErrorAction SilentlyContinue).NameServer
    if ($null -eq $value) { return '' }
    ("$value".Trim() -replace '[ ,]+', ', ')
}

# What was set by hand and would be gone after the reset, adapter by adapter.
$adapters = @(Get-NetAdapter | Sort-Object -Property InterfaceIndex)
$manualAddresses = @(Get-NetIPAddress -ErrorAction SilentlyContinue | Where-Object { $_.PrefixOrigin -eq 'Manual' })
$defaultRoutes = @(Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { ($_.DestinationPrefix -eq '0.0.0.0/0' -or $_.DestinationPrefix -eq '::/0') -and $_.NextHop -ne '0.0.0.0' -and $_.NextHop -ne '::' })
$byHand = @()
foreach ($adapter in $adapters) {
    $index = $adapter.InterfaceIndex
    $guid = "$($adapter.InterfaceGuid)"
    $own = @($manualAddresses | Where-Object { $_.InterfaceIndex -eq $index } | Sort-Object -Property AddressFamily, IPAddress | ForEach-Object { '{0}/{1}' -f ($_.IPAddress -replace '%.*$', ''), $_.PrefixLength })
    if ($own.Count -gt 0) {
        $via = @($defaultRoutes | Where-Object { $_.InterfaceIndex -eq $index } | ForEach-Object { $_.NextHop } | Select-Object -Unique)
        $gateway = if ($via.Count -gt 0) { ', gateway {0}' -f ($via -join ', ') } else { '' }
        $byHand += '{0}: static address {1}{2}' -f $adapter.Name, ($own -join ', '), $gateway
    }
    $dns4 = Get-ManualDns 'Tcpip' $guid
    $dns6 = Get-ManualDns 'Tcpip6' $guid
    $dns = @($dns4, $dns6 | Where-Object { $_ }) -join ', '
    if ($dns) { $byHand += '{0}: DNS servers set by hand: {1}' -f $adapter.Name, $dns }
}

Write-Output '== Settings made by hand, which a reset discards =='
if ($byHand.Count -eq 0) {
    Write-Output 'None: no adapter has an address or DNS servers that were set by hand.'
} else {
    $byHand | ForEach-Object { Write-Output $_ }
    Write-Output 'After the reset these adapters ask DHCP for everything. The lines above are what to set again.'
}
Write-Output ''

if ($byHand.Count -gt 0 -and -not $Force) {
    $would = if ($WhatIfPreference) { 'would be reset' } else { 'was reset' }
    Write-Output ('Result: nothing {0}: the reset would discard the settings made by hand that are listed above, and the computer could lose its network. Run it with -Force once that is understood.' -f $would)
    exit 1
}

$netsh = Join-Path -Path $env:SystemRoot -ChildPath 'System32\netsh.exe'
$steps = @(
    [pscustomobject]@{ What = 'the Winsock catalog'; Arguments = @('winsock', 'reset') },
    [pscustomobject]@{ What = 'the IPv4 settings'; Arguments = @('interface', 'ipv4', 'reset') },
    [pscustomobject]@{ What = 'the IPv6 settings'; Arguments = @('interface', 'ipv6', 'reset') }
)
$done = @()
$failed = @()
foreach ($step in $steps) {
    if ($PSCmdlet.ShouldProcess($step.What, 'reset to the defaults of Windows')) {
        Write-Output ('== netsh {0} ==' -f ($step.Arguments -join ' '))
        Invoke-Native $netsh $step.Arguments | Where-Object { $_.Trim() } | ForEach-Object { Write-Output $_.TrimEnd() }
        if ($script:NativeExit -eq 0) {
            $done += $step.What
        } else {
            Write-Output ('netsh ended with code {0}.' -f $script:NativeExit)
            $failed += $step.What
        }
        Write-Output ''
    }
}

if ($WhatIfPreference) {
    Write-Output 'Result: nothing was changed (dry run); the Winsock catalog and the IPv4 and IPv6 settings would be reset, and a restart would be needed.'
    exit 0
}
if ($failed.Count -gt 0) {
    $partly = if ($done.Count -gt 0) { '{0} was reset; ' -f ($done -join ' and ') } else { '' }
    Write-Output ('Result: {0}netsh reported a failure for {1}: read its lines above. Restart the computer for what was reset to take effect.' -f $partly, ($failed -join ' and '))
    exit 1
}
Write-Output 'Result: the Winsock catalog and the IPv4 and IPv6 settings were reset. Restart the computer for it to take effect.'
exit 0
