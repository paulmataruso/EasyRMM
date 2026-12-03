<#
.SYNOPSIS
Checks step by step that this computer reaches the internet: address, gateway, DNS servers and a TCP connection.

.DESCRIPTION
EasyRMM built-in script win.network.connectivity-check. Read-only.
Exit code 0: the target's name resolves and TCP port 443 on it connects.
Exit code 1: the name does not resolve, or the connection fails.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$Target = 'example.com'
)

$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string]$State, [string]$Text)
    Write-Output ('{0,-5} {1}' -f $State, $Text)
}

# Why a connection failed, by the socket's error code: the message is in the computer's language, the code is not.
function Get-SocketProblem {
    param($ErrorRecord)
    $inner = $ErrorRecord.Exception.GetBaseException()
    if ($inner -isnot [System.Net.Sockets.SocketException]) { return $inner.GetType().Name }
    switch ("$($inner.SocketErrorCode)") {
        'ConnectionRefused' { 'the connection was refused' }
        'TimedOut' { 'no answer in time' }
        'HostUnreachable' { 'the host cannot be reached' }
        'NetworkUnreachable' { 'the network cannot be reached' }
        default { 'socket error {0}' -f $inner.SocketErrorCode }
    }
}

# One TCP connection attempt, with a time limit of its own: Windows itself waits 21 seconds.
function Test-TcpConnect {
    param([System.Net.IPAddress]$Address, [int]$Port, [int]$TimeoutMs)
    $client = New-Object -TypeName System.Net.Sockets.TcpClient -ArgumentList $Address.AddressFamily
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $connected = $false
    $problem = ''
    try {
        $pending = $client.BeginConnect($Address, $Port, $null, $null)
        if ($pending.AsyncWaitHandle.WaitOne($TimeoutMs)) {
            $client.EndConnect($pending)
            $connected = $true
        } else {
            $problem = 'no answer within {0} seconds' -f [int]($TimeoutMs / 1000)
        }
    } catch {
        $problem = Get-SocketProblem $_
    } finally {
        $watch.Stop()
        $client.Close()
    }
    [pscustomobject]@{ Connected = $connected; Milliseconds = $watch.ElapsedMilliseconds; Problem = $problem }
}

$targetAddress = $null
$targetIsAddress = [System.Net.IPAddress]::TryParse($Target, [ref]$targetAddress) -and ($Target -match '^(\d{1,3}\.){3}\d{1,3}$' -or $Target -match ':')
$warnings = @()

# Step 1: an address and a default gateway.
Write-Output '== Address and default gateway =='
$connected = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | Sort-Object -Property InterfaceIndex)
$addresses = @(Get-NetIPAddress -ErrorAction SilentlyContinue)
$defaultRoutes = @(Get-NetRoute -ErrorAction SilentlyContinue | Where-Object { ($_.DestinationPrefix -eq '0.0.0.0/0' -or $_.DestinationPrefix -eq '::/0') -and $_.NextHop -ne '0.0.0.0' -and $_.NextHop -ne '::' })
$gateways = @()
if ($connected.Count -eq 0) {
    Write-Step 'WARN' 'No network adapter is connected.'
    $warnings += 'no adapter is connected'
}
foreach ($adapter in $connected) {
    $index = $adapter.InterfaceIndex
    $own = @($addresses | Where-Object { $_.InterfaceIndex -eq $index -and $_.IPAddress -notlike 'fe80:*' })
    $own4 = @($own | Where-Object { $_.AddressFamily -eq 'IPv4' } | Sort-Object -Property IPAddress | ForEach-Object { $_.IPAddress })
    $own6 = @($own | Where-Object { $_.AddressFamily -eq 'IPv6' })
    $via = @($defaultRoutes | Where-Object { $_.InterfaceIndex -eq $index } | Sort-Object -Property AddressFamily, RouteMetric | ForEach-Object { $_.NextHop } | Select-Object -Unique)
    $parts = @()
    if ($own4.Count -gt 0) { $parts += $own4 -join ', ' }
    if ($own6.Count -eq 1) { $parts += '1 IPv6 address' } elseif ($own6.Count -gt 1) { $parts += '{0} IPv6 addresses' -f $own6.Count }
    $shown = $parts -join ' and '
    $selfAssigned = @($own4 | Where-Object { $_ -like '169.254.*' })
    if ($selfAssigned.Count -gt 0) {
        Write-Step 'WARN' ('{0} has the automatic private address {1}: no DHCP server answered.' -f $adapter.Name, $selfAssigned[0])
        $warnings += '{0} got no address from DHCP' -f $adapter.Name
    } elseif ($own.Count -eq 0) {
        Write-Step 'WARN' ('{0} is connected and has no address.' -f $adapter.Name)
    } elseif ($via.Count -eq 0) {
        Write-Step 'note' ('{0} has {1} and no default gateway.' -f $adapter.Name, $shown)
    } else {
        Write-Step 'ok' ('{0} has {1}; default gateway {2}.' -f $adapter.Name, $shown, ($via -join ', '))
    }
    foreach ($hop in $via) { $gateways += [pscustomobject]@{ Address = $hop; InterfaceIndex = $index } }
}
if ($connected.Count -gt 0 -and $gateways.Count -eq 0) {
    Write-Step 'WARN' 'No connected adapter has a default gateway.'
    $warnings += 'there is no default gateway'
}
Write-Output ''

# Step 2: the gateway answers a ping. Many gateways do not, so this never fails the check.
Write-Output '== Default gateway answers a ping =='
if ($gateways.Count -eq 0) { Write-Step 'note' 'There is no default gateway to ping.' }
$ping = New-Object -TypeName System.Net.NetworkInformation.Ping
foreach ($gateway in $gateways) {
    $address = [System.Net.IPAddress]::Parse($gateway.Address)
    if ($address.IsIPv6LinkLocal) { $address.ScopeId = $gateway.InterfaceIndex }
    $answer = $null
    for ($sent = 0; $sent -lt 2 -and -not $answer; $sent++) {
        try { $reply = $ping.Send($address, 2000) } catch { $reply = $null }
        if ($reply -and $reply.Status -eq 'Success') { $answer = $reply }
    }
    if ($answer) {
        Write-Step 'ok' ('{0} answers ({1}).' -f $gateway.Address, $(if ($answer.RoundtripTime -lt 1) { 'under 1 ms' } else { '{0} ms' -f $answer.RoundtripTime }))
    } else {
        Write-Step 'note' ('{0} does not answer a ping. Many gateways do not: this alone is not a fault.' -f $gateway.Address)
    }
}
$ping.Dispose()
Write-Output ''

# Step 3: each DNS server resolves the name.
Write-Output $(if ($targetIsAddress) { '== DNS ==' } else { '== DNS servers resolve {0} ==' -f $Target })
$resolvedBy = 0
$servers = @()
if ($targetIsAddress) {
    Write-Step 'note' 'The target is an address: there is no name to resolve.'
} else {
    $indexes = @($connected | ForEach-Object { $_.InterfaceIndex })
    # fec0:0:0:ffff::1 to ::3 are what Windows shows when an interface has no IPv6 DNS server at all.
    $servers = @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue | Where-Object { $indexes -contains $_.InterfaceIndex } | Sort-Object -Property AddressFamily | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ -notlike 'fec0:0:0:ffff::*' } | Select-Object -Unique)
    if ($servers.Count -eq 0) { Write-Step 'FAIL' 'No DNS server is set on a connected adapter.' }
    # One lookup that Windows answers by itself and sends nowhere, thrown away: the first call is slow to start, and
    # the first server would look slow.
    try { $null = Resolve-DnsName -Name 'localhost' -CacheOnly -ErrorAction SilentlyContinue } catch { $null = $_ }
    foreach ($server in $servers) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $found = @()
        $problem = ''
        foreach ($type in 'A', 'AAAA') {
            try {
                $found = @(Resolve-DnsName -Name $Target -Type $type -Server $server -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { "$($_.Section)" -eq 'Answer' -and $_.IPAddress } | ForEach-Object { $_.IPAddress })
            } catch {
                # The error's identifier is the same in every language; its message is not.
                $errorId = ($_.FullyQualifiedErrorId -split ',')[0]
                $problem = switch -Regex ($errorId) {
                    'ERROR_TIMEOUT' { 'did not answer in time'; break }
                    'RCODE_NAME_ERROR' { 'says the name does not exist'; break }
                    'RCODE_SERVER_FAILURE' { 'answered with a server failure'; break }
                    'RCODE_REFUSED' { 'refused the question'; break }
                    default { 'failed ({0})' -f $errorId }
                }
            }
            if ($found.Count -gt 0 -or $problem) { break }
        }
        $watch.Stop()
        if ($found.Count -gt 0) {
            $resolvedBy++
            Write-Step 'ok' ('{0} answers {1} ({2} ms).' -f $server, ($found -join ', '), $watch.ElapsedMilliseconds)
        } elseif ($problem) {
            Write-Step 'FAIL' ('{0} {1} ({2} ms).' -f $server, $problem, $watch.ElapsedMilliseconds)
        } else {
            Write-Step 'FAIL' ('{0} has no address for the name ({1} ms).' -f $server, $watch.ElapsedMilliseconds)
        }
    }
}
Write-Output ''

# What the connection goes to: the answer Windows itself gives, which also knows the hosts file and the DNS cache.
$targets = @()
if ($targetIsAddress) {
    $targets = @($targetAddress)
} else {
    try { $targets = @([System.Net.Dns]::GetHostAddresses($Target)) } catch { $targets = @() }
}
if (-not $targetIsAddress -and ($resolvedBy -eq 0 -or $targets.Count -eq 0)) {
    $why = if ($servers.Count -eq 0) { 'no DNS server is set' } elseif ($resolvedBy -eq 0) { 'none of the {0} DNS servers resolved it' -f $servers.Count } else { 'Windows could not resolve it' }
    Write-Output ('Result: {0} does not resolve: {1}.' -f $Target, $why)
    exit 1
}
if (-not $targetIsAddress -and $resolvedBy -lt $servers.Count) {
    $warnings += '{0} of {1} DNS servers did not resolve the name' -f ($servers.Count - $resolvedBy), $servers.Count
}

# Step 4: a TCP connection to port 443.
Write-Output ('== TCP port 443 on {0} ==' -f $Target)
$best = $null
$lastProblem = ''
# One attempt that fails at once and sends nothing, thrown away: the first call is slow to start, and would look slow.
$null = Test-TcpConnect -Address ([System.Net.IPAddress]::Any) -Port 443 -TimeoutMs 200
foreach ($address in @($targets | Select-Object -First 4)) {
    $attempt = Test-TcpConnect -Address $address -Port 443 -TimeoutMs 5000
    if ($attempt.Connected) {
        Write-Step 'ok' ('{0} connects ({1} ms).' -f $address, $attempt.Milliseconds)
        $best = $attempt
        break
    }
    $lastProblem = $attempt.Problem
    Write-Step 'WARN' ('{0} does not connect: {1} ({2} ms).' -f $address, $attempt.Problem, $attempt.Milliseconds)
}
Write-Output ''

if (-not $best) {
    $prefix = if ($targetIsAddress) { '' } else { '{0} resolves, but ' -f $Target }
    Write-Output ('Result: {0}TCP port 443 on {1} does not connect: {2}.' -f $prefix, $Target, $lastProblem)
    exit 1
}
$also = if ($warnings.Count -gt 0) { ' Note: ' + ($warnings -join '; ') + '.' } else { '' }
if ($targetIsAddress) {
    Write-Output ('Result: TCP port 443 on {0} connects in {1} ms.{2}' -f $Target, $best.Milliseconds, $also)
} else {
    Write-Output ('Result: {0} resolves and its TCP port 443 connects in {1} ms.{2}' -f $Target, $best.Milliseconds, $also)
}
exit 0
