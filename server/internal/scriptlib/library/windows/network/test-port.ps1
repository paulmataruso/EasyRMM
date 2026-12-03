<#
.SYNOPSIS
Tests whether a TCP port on another computer accepts a connection, on each of the name's addresses, with the time.

.DESCRIPTION
EasyRMM built-in script win.network.test-port. Read-only.
Exit code 0: the port accepted a connection on at least one address.
Exit code 1: it did not on any, or the name does not resolve.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$ComputerName,

    [Parameter(Mandatory = $true)]
    [ValidateRange(1, 65535)]
    [int]$Port,

    [ValidateRange(1, 30)]
    [int]$TimeoutSeconds = 5
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Why a connection failed, by the socket's error code: the message is in the computer's language, the code is not.
function Get-SocketProblem {
    param($ErrorRecord)
    $inner = $ErrorRecord.Exception.GetBaseException()
    if ($inner -isnot [System.Net.Sockets.SocketException]) { return $inner.GetType().Name }
    switch ("$($inner.SocketErrorCode)") {
        'ConnectionRefused' { 'refused' }
        'TimedOut' { 'no answer' }
        'HostUnreachable' { 'host cannot be reached' }
        'NetworkUnreachable' { 'network cannot be reached' }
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
            $problem = 'no answer'
        }
    } catch {
        $problem = Get-SocketProblem $_
    } finally {
        $watch.Stop()
        $client.Close()
    }
    [pscustomobject]@{ Connected = $connected; Milliseconds = $watch.ElapsedMilliseconds; Problem = $problem }
}

$literal = $null
if ([System.Net.IPAddress]::TryParse($ComputerName, [ref]$literal) -and ($ComputerName -match '^(\d{1,3}\.){3}\d{1,3}$' -or $ComputerName -match ':')) {
    $addresses = @($literal)
} else {
    try {
        $addresses = @([System.Net.Dns]::GetHostAddresses($ComputerName))
    } catch {
        $addresses = @()
    }
    if ($addresses.Count -eq 0) {
        Write-Output ('Result: the name {0} does not resolve to an address.' -f $ComputerName)
        exit 1
    }
}

# One attempt that fails at once and sends nothing, thrown away: the first call is slow to start, and the first
# address would look slow.
$null = Test-TcpConnect -Address ([System.Net.IPAddress]::Any) -Port $Port -TimeoutMs 200

$most = 8
$tried = @($addresses | Select-Object -First $most)
$rows = @(foreach ($address in $tried) {
        $attempt = Test-TcpConnect -Address $address -Port $Port -TimeoutMs (1000 * $TimeoutSeconds)
        [pscustomobject]@{
            Address   = "$address"
            Port      = $Port
            State     = if ($attempt.Connected) { 'open' } else { $attempt.Problem }
            'Time ms' = $attempt.Milliseconds
        }
    })
Write-Table $rows
if ($addresses.Count -gt $most) {
    Write-Output ('{0} more addresses of the name were not tried.' -f ($addresses.Count - $most))
}
Write-Output ''

$open = @($rows | Where-Object { $_.State -eq 'open' })
if ($open.Count -eq 0) {
    $states = @($rows | ForEach-Object { $_.State } | Select-Object -Unique) -join ', '
    $hint = if ($states -eq 'no answer') { ' within {0} seconds: a firewall drops it, or the computer is off' -f $TimeoutSeconds } elseif ($states -eq 'refused') { ': the computer answers, and nothing listens on the port' } else { '' }
    Write-Output ('Result: TCP port {0} on {1} is not reachable ({2}{3}).' -f $Port, $ComputerName, $states, $hint)
    exit 1
}
$fastest = ($open | Sort-Object -Property 'Time ms' | Select-Object -First 1)
if ($rows.Count -eq 1) {
    Write-Output ('Result: TCP port {0} on {1} is open; it answered in {2} ms.' -f $Port, $ComputerName, $fastest.'Time ms')
} else {
    Write-Output ('Result: TCP port {0} on {1} is open on {2} of {3} addresses; the fastest, {4}, answered in {5} ms.' -f $Port, $ComputerName, $open.Count, $rows.Count, $fastest.Address, $fastest.'Time ms')
}
exit 0
