<#
.SYNOPSIS
Shows how every network adapter is set up: addresses, gateway, DNS servers, DHCP lease and network profile.

.DESCRIPTION
EasyRMM built-in script win.network.configuration. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    $label = $Name + ':'
    foreach ($item in @($Value)) {
        Write-Output ('{0,-19} {1}' -f $label, $item)
        $label = ''
    }
}

function Format-Speed {
    param($BitsPerSecond)
    $bits = [double]$BitsPerSecond
    $invariant = [cultureinfo]::InvariantCulture
    if ($bits -ge 1e9) { return ([math]::Round($bits / 1e9, 1)).ToString($invariant) + ' Gbps' }
    if ($bits -ge 1e6) { return ([math]::Round($bits / 1e6, 1)).ToString($invariant) + ' Mbps' }
    if ($bits -gt 0) { return ([math]::Round($bits / 1e3, 1)).ToString($invariant) + ' Kbps' }
    'unknown'
}

# The servers an interface was given by hand, as the registry holds them; empty when they come from DHCP.
function Get-ManualDns {
    param([string]$Stack, [string]$InterfaceGuid)
    $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\{0}\Parameters\Interfaces\{1}' -f $Stack, $InterfaceGuid
    $value = (Get-ItemProperty -LiteralPath $path -Name NameServer -ErrorAction SilentlyContinue).NameServer
    if ($null -eq $value) { return '' }
    "$value".Trim()
}

$adapters = @(Get-NetAdapter | Sort-Object -Property InterfaceIndex)
$connected = @($adapters | Where-Object { $_.Status -eq 'Up' })
$others = @($adapters | Where-Object { $_.Status -ne 'Up' })

$addresses = @(Get-NetIPAddress -ErrorAction SilentlyContinue)
$defaultRoutes = @(Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix -eq '0.0.0.0/0' -or $_.DestinationPrefix -eq '::/0' })
$dnsServers = @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue)
$dnsClients = @(Get-DnsClient -ErrorAction SilentlyContinue)
$profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
$settings = @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = True')

$tcpip = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' -ErrorAction SilentlyContinue
$primarySuffix = if ($tcpip -and $tcpip.Domain) { $tcpip.Domain } else { 'none' }
$searchList = @((Get-DnsClientGlobalSetting -ErrorAction SilentlyContinue).SuffixSearchList | Where-Object { $_ })

Write-Output '== Computer =='
Write-Pair 'Host name' $env:COMPUTERNAME
Write-Pair 'Primary DNS suffix' $primarySuffix
Write-Pair 'DNS search list' $(if ($searchList.Count -gt 0) { $searchList -join ', ' } else { 'none (the primary and the adapter suffixes are used)' })
Write-Output ''

$summary = @()
foreach ($adapter in $connected) {
    $index = $adapter.InterfaceIndex
    $guid = "$($adapter.InterfaceGuid)"
    $mine = @($addresses | Where-Object { $_.InterfaceIndex -eq $index })

    $ipv4 = @($mine | Where-Object { $_.AddressFamily -eq 'IPv4' } | Sort-Object -Property IPAddress | ForEach-Object {
            $text = '{0}/{1}' -f $_.IPAddress, $_.PrefixLength
            if ($_.IPAddress -like '169.254.*') { $text += ' (automatic private address: no DHCP server answered)' }
            if ($_.AddressState -ne 'Preferred') { $text += ' (state: {0})' -f $_.AddressState }
            $text
        })
    $ipv6 = @($mine | Where-Object { $_.AddressFamily -eq 'IPv6' } | Sort-Object -Property @{ Expression = { $_.IPAddress -like 'fe80:*' } }, @{ Expression = { $_.SuffixOrigin -eq 'Random' } }, IPAddress | ForEach-Object {
            $text = '{0}/{1}' -f ($_.IPAddress -replace '%.*$', ''), $_.PrefixLength
            if ($_.IPAddress -like 'fe80:*') { $text += ' (link-local)' } elseif ($_.SuffixOrigin -eq 'Random') { $text += ' (temporary)' }
            if ($_.AddressState -ne 'Preferred') { $text += ' (state: {0})' -f $_.AddressState }
            $text
        })
    $gateways = @($defaultRoutes | Where-Object { $_.InterfaceIndex -eq $index -and $_.NextHop -ne '0.0.0.0' -and $_.NextHop -ne '::' } | Sort-Object -Property AddressFamily, RouteMetric | ForEach-Object { $_.NextHop } | Select-Object -Unique)

    # fec0:0:0:ffff::1 to ::3 are what Windows shows when an interface has no IPv6 DNS server at all.
    $dns4 = @($dnsServers | Where-Object { $_.InterfaceIndex -eq $index -and $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses })
    $dns6 = @($dnsServers | Where-Object { $_.InterfaceIndex -eq $index -and $_.AddressFamily -eq 23 } | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ -notlike 'fec0:0:0:ffff::*' })
    $manual4 = Get-ManualDns 'Tcpip' $guid
    $manual6 = Get-ManualDns 'Tcpip6' $guid
    $dnsLines = @()
    if ($dns4.Count -gt 0) { $dnsLines += '{0} ({1})' -f ($dns4 -join ', '), $(if ($manual4) { 'set by hand' } else { 'automatic' }) }
    if ($dns6.Count -gt 0) { $dnsLines += '{0} ({1})' -f ($dns6 -join ', '), $(if ($manual6) { 'set by hand' } else { 'automatic' }) }

    $setting = $settings | Where-Object { $_.InterfaceIndex -eq $index } | Select-Object -First 1
    $dhcp = 'unknown'
    $usesDhcp = $false
    if ($setting) {
        if ($setting.DHCPEnabled) {
            $usesDhcp = $true
            $dhcp = 'yes'
            if ($setting.DHCPServer) { $dhcp += ', server ' + $setting.DHCPServer }
            if ($setting.DHCPLeaseObtained -and $setting.DHCPLeaseExpires) {
                $dhcp += ', lease from {0} to {1}' -f $setting.DHCPLeaseObtained.ToString('yyyy-MM-dd HH:mm'), $setting.DHCPLeaseExpires.ToString('yyyy-MM-dd HH:mm')
            }
        } else {
            $dhcp = 'no (static address)'
        }
    }

    $network = $profiles | Where-Object { $_.InterfaceIndex -eq $index } | Select-Object -First 1
    $profileText = 'unknown'
    if ($network) {
        $category = switch ("$($network.NetworkCategory)") {
            'DomainAuthenticated' { 'domain' }
            'Private' { 'private' }
            'Public' { 'public' }
            default { "$($network.NetworkCategory)" }
        }
        $profileText = '{0} (network "{1}")' -f $category, $network.Name
    }
    $suffix = ($dnsClients | Where-Object { $_.InterfaceIndex -eq $index } | Select-Object -First 1).ConnectionSpecificSuffix

    Write-Output ('== {0} ==' -f $adapter.Name)
    Write-Pair 'Description' $adapter.InterfaceDescription
    Write-Pair 'MAC address' $(if ($adapter.MacAddress) { $adapter.MacAddress } else { 'none' })
    Write-Pair 'Speed' (Format-Speed $adapter.Speed)
    Write-Pair 'IPv4 address' $(if ($ipv4.Count -gt 0) { $ipv4 } else { 'none' })
    Write-Pair 'IPv6 address' $(if ($ipv6.Count -gt 0) { $ipv6 } else { 'none' })
    Write-Pair 'Default gateway' $(if ($gateways.Count -gt 0) { $gateways } else { 'none' })
    Write-Pair 'DNS servers' $(if ($dnsLines.Count -gt 0) { $dnsLines } else { 'none' })
    Write-Pair 'DNS suffix' $(if ($suffix) { $suffix } else { 'none' })
    Write-Pair 'DHCP' $dhcp
    Write-Pair 'Network profile' $profileText
    Write-Output ''

    $first = if ($ipv4.Count -gt 0) { ($ipv4[0] -split ' ')[0] } elseif ($ipv6.Count -gt 0) { ($ipv6[0] -split ' ')[0] } else { 'no address' }
    $how = if ($usesDhcp) { 'DHCP' } elseif ($setting) { 'static' } else { 'unknown' }
    $summary += '{0} has {1} ({2})' -f $adapter.Name, $first, $how
}

Write-Output '== Adapters that are not connected =='
if ($others.Count -eq 0) {
    Write-Output 'None.'
} else {
    foreach ($adapter in $others) {
        Write-Output ('{0}: {1} ({2})' -f $adapter.Name, $adapter.Status.ToLower(), $adapter.InterfaceDescription)
    }
}
Write-Output ''

if ($connected.Count -eq 0) {
    Write-Output ('Result: no network adapter is connected ({0} not connected).' -f $others.Count)
    exit 0
}
$noun = if ($connected.Count -eq 1) { 'adapter is' } else { 'adapters are' }
Write-Output ('Result: {0} {1} connected: {2}; {3} not connected.' -f $connected.Count, $noun, ($summary -join ', '), $others.Count)
exit 0
