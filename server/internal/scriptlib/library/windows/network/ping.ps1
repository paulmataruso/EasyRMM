<#
.SYNOPSIS
Pings a host and shows each reply's time, then the loss and the shortest, average and longest time.

.DESCRIPTION
EasyRMM built-in script win.network.ping. Read-only.
Exit code 0: at least one reply came back. Exit code 1: none did, or the name does not resolve.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$Target,

    [ValidateRange(1, 100)]
    [int]$Count = 4
)

$ErrorActionPreference = 'Stop'

function Format-Time {
    param($Milliseconds)
    if ($Milliseconds -lt 1) { return 'under 1 ms' }
    '{0} ms' -f [int][math]::Round($Milliseconds)
}

$waitMs = 2000
$howOften = if ($Count -eq 1) { 'once' } else { '{0} times' -f $Count }
$pings = if ($Count -eq 1) { 'ping' } else { 'pings' }

$literal = $null
if ([System.Net.IPAddress]::TryParse($Target, [ref]$literal) -and ($Target -match '^(\d{1,3}\.){3}\d{1,3}$' -or $Target -match ':')) {
    $address = $literal
    Write-Output ('Pinging {0} {1}, with 32 bytes.' -f $address, $howOften)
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
    # The first address is the one Windows prefers, as ping.exe would use.
    $address = $resolved[0]
    Write-Output ('Pinging {0} at {1} {2}, with 32 bytes.' -f $Target, $address, $howOften)
}
Write-Output ''

$payload = New-Object -TypeName byte[] -ArgumentList 32
$ping = New-Object -TypeName System.Net.NetworkInformation.Ping
$times = @()
for ($number = 1; $number -le $Count; $number++) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $line = ''
    try {
        $reply = $ping.Send($address, $waitMs, $payload)
        if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            $times += [int]$reply.RoundtripTime
            $ttl = if ($reply.Options) { ', TTL {0}' -f $reply.Options.Ttl } else { '' }
            $line = 'reply from {0}: {1}{2}' -f $reply.Address, (Format-Time $reply.RoundtripTime), $ttl
        } elseif ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::TimedOut) {
            $line = 'no reply within {0} seconds' -f [int]($waitMs / 1000)
        } else {
            # The status as words: DestinationHostUnreachable becomes "destination host unreachable".
            $words = ("$($reply.Status)" -creplace '([a-z])([A-Z])', '$1 $2').ToLower()
            $from = if ($reply.Address -and "$($reply.Address)" -ne '0.0.0.0' -and "$($reply.Address)" -ne '::') { ' (reported by {0})' -f $reply.Address } else { '' }
            $line = '{0}{1}' -f $words, $from
        }
    } catch {
        $line = 'could not be sent ({0})' -f $_.Exception.GetBaseException().GetType().Name
    }
    $watch.Stop()
    Write-Output ('{0,3}: {1}' -f $number, $line)
    # One ping a second, as ping.exe does.
    if ($number -lt $Count -and $watch.ElapsedMilliseconds -lt 1000) {
        Start-Sleep -Milliseconds (1000 - $watch.ElapsedMilliseconds)
    }
}
$ping.Dispose()
Write-Output ''

$received = $times.Count
$lostPercent = [int][math]::Round(100 * ($Count - $received) / $Count)
if ($received -eq 0) {
    $none = if ($Count -eq 1) { 'did not answer the ping' } else { 'answered none of {0} pings' -f $Count }
    Write-Output ('Result: {0} {1}. A host that is up may still not answer: many firewalls drop pings.' -f $Target, $none)
    exit 1
}
$measure = $times | Measure-Object -Minimum -Maximum -Average
Write-Output ('Sent {0}, received {1}, lost {2} ({3}%).' -f $Count, $received, ($Count - $received), $lostPercent)
Write-Output ('Shortest {0}, average {1}, longest {2}.' -f (Format-Time $measure.Minimum), (Format-Time $measure.Average), (Format-Time $measure.Maximum))
Write-Output ''
Write-Output ('Result: {0} answered {1} of {2} {3} ({4}% lost), in {5} on average.' -f $Target, $received, $Count, $pings, $lostPercent, (Format-Time $measure.Average))
exit 0
