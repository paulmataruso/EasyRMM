<#
.SYNOPSIS
Traces the route to a host: every router on the way, hop by hop, with its address and answer times.

.DESCRIPTION
EasyRMM built-in script win.network.trace-route. Read-only.
Exit code 0: the trace ran, whether or not it reached the host. Exit code 1: the name does not resolve.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$Target,

    [ValidateRange(1, 64)]
    [int]$MaxHops = 30
)

$ErrorActionPreference = 'Stop'

# The lines of a table, without the empty ones around it. The first line keeps its leading spaces: a column of
# numbers is set to the right, and its heading with it.
function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

$waitMs = 1500
$probes = 3
# A host that drops pings leaves every hop after the last router silent: stop there instead of waiting out the rest.
$silentLimit = 8

$literal = $null
if ([System.Net.IPAddress]::TryParse($Target, [ref]$literal) -and ($Target -match '^(\d{1,3}\.){3}\d{1,3}$' -or $Target -match ':')) {
    $address = $literal
    Write-Output ('Tracing the route to {0}, over at most {1} hops.' -f $address, $MaxHops)
} else {
    try {
        $resolved = @([System.Net.Dns]::GetHostAddresses($Target))
    } catch {
        $resolved = @()
    }
    if ($resolved.Count -eq 0) {
        Write-Output ('Result: the name {0} does not resolve to an address.' -f $Target)
        exit 1
    }
    # The first address is the one Windows prefers, as tracert.exe would use.
    $address = $resolved[0]
    Write-Output ('Tracing the route to {0} at {1}, over at most {2} hops.' -f $Target, $address, $MaxHops)
}
Write-Output ''

$payload = New-Object -TypeName byte[] -ArgumentList 32
$ping = New-Object -TypeName System.Net.NetworkInformation.Ping

# This computer's own addresses: when one of them reports a failure, it is the computer speaking, not a router.
$ownAddresses = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | ForEach-Object { $_.GetIPProperties().UnicastAddresses } | ForEach-Object { "$($_.Address)" -replace '%.*$', '' })

# One ping that may travel only so many hops: the router where it runs out says so, and so shows itself. The
# reply's own time is empty for a router's answer, so the time is taken here.
function Send-Probe {
    param($Ping, [System.Net.IPAddress]$Address, [int]$Hops, [int]$WaitMs, [byte[]]$Payload)
    $options = New-Object -TypeName System.Net.NetworkInformation.PingOptions -ArgumentList $Hops, $true
    $reply = $null
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $reply = $Ping.Send($Address, $WaitMs, $Payload, $options)
    } catch {
        $reply = $null
    }
    $watch.Stop()
    [pscustomobject]@{ Reply = $reply; Milliseconds = $watch.ElapsedMilliseconds }
}

# One ping to the computer itself first, thrown away: the first call is slow to start, and hop 1 would look slow.
$loopback = if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { [System.Net.IPAddress]::IPv6Loopback } else { [System.Net.IPAddress]::Loopback }
$null = Send-Probe -Ping $ping -Address $loopback -Hops 1 -WaitMs 500 -Payload $payload

$rows = @()
$reached = $false
$stopped = ''
$lastRouter = ''
$lastRouterHop = 0
$silent = 0
for ($hop = 1; $hop -le $MaxHops -and -not $reached -and -not $stopped; $hop++) {
    $from = @()
    $times = @()
    $problem = ''
    for ($probe = 0; $probe -lt $probes; $probe++) {
        $sent = Send-Probe -Ping $ping -Address $address -Hops $hop -WaitMs $waitMs -Payload $payload
        $reply = $sent.Reply
        $status = if ($reply) { "$($reply.Status)" } else { 'NotSent' }
        if ($status -eq 'Success' -or $status -eq 'TtlExpired' -or $status -eq 'TimeExceeded') {
            $from += "$($reply.Address)"
            $times += $(if ($sent.Milliseconds -lt 1) { '<1 ms' } else { '{0} ms' -f $sent.Milliseconds })
            if ($status -eq 'Success') { $reached = $true }
        } elseif ($status -eq 'TimedOut') {
            $times += '*'
        } else {
            # A router that says the way ends here: DestinationNetUnreachable becomes "destination net unreachable".
            $times += '!'
            $problem = ($status -creplace '([a-z])([A-Z])', '$1 $2').ToLower()
            if ($reply -and $reply.Address) { $from += "$($reply.Address)" }
        }
    }
    $who = @($from | Where-Object { $_ -and $_ -ne '0.0.0.0' -and $_ -ne '::' } | ForEach-Object { $_ -replace '%.*$', '' } | Select-Object -Unique)
    $isSelf = $problem -and $who.Count -gt 0 -and $ownAddresses -contains $who[0]
    if ($who.Count -gt 0) {
        $silent = 0
        if (-not $reached -and -not $isSelf) {
            $lastRouter = $who[0]
            $lastRouterHop = $hop
        }
    } else {
        $silent++
    }
    $rows += [pscustomobject]@{
        Hop     = $hop
        Address = if ($isSelf) { '{0} (this computer)' -f $who[0] } elseif ($who.Count -gt 0) { $who -join ', ' } else { 'no answer' }
        Time1   = $times[0]
        Time2   = $times[1]
        Time3   = $times[2]
        Note    = $problem
    }
    if ($isSelf) {
        $stopped = 'this computer itself finds no way there: {0}' -f $problem
    } elseif ($problem) {
        $stopped = 'a router reported: {0}' -f $problem
    } elseif ($silent -ge $silentLimit -and -not $reached) {
        $stopped = 'no answer from {0} hops in a row' -f $silentLimit
    }
}
$ping.Dispose()

if (@($rows | Where-Object { $_.Note }).Count -gt 0) {
    Write-Table $rows
} else {
    Write-Table ($rows | Select-Object -Property Hop, Address, Time1, Time2, Time3)
}
Write-Output ''
Write-Output '* is a ping that got no answer; many routers answer only some, or none.'
Write-Output ''

$last = if ($lastRouter) { 'the last router that answered was {0} (hop {1})' -f $lastRouter, $lastRouterHop } else { 'no router on the way answered' }
if ($reached) {
    $hops = $rows.Count
    $word = if ($hops -eq 1) { 'hop' } else { 'hops' }
    Write-Output ('Result: {0} was reached in {1} {2}.' -f $Target, $hops, $word)
} elseif ($stopped) {
    Write-Output ('Result: the trace did not reach {0} and stopped after hop {1} ({2}); {3}.' -f $Target, $rows.Count, $stopped, $last)
} else {
    Write-Output ('Result: the trace did not reach {0} within {1} hops; {2}.' -f $Target, $MaxHops, $last)
}
exit 0
