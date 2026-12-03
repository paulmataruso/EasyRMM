<#
.SYNOPSIS
Shows the public IP address this computer reaches the internet from, as a web service sees it.

.DESCRIPTION
EasyRMM built-in script win.network.public-ip. Read-only.
It makes one web request, to the service that -Service names and to nothing else; it does not follow a redirect.
Exit code 0: the service answered with an IP address. Exit code 1: it did not answer, or not with an IP address.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^https://[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/?=&%+-]{0,500})?$')]
    [string]$Service = 'https://api.ipify.org'
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# Windows PowerShell 5.1 on older Windows offers a server only TLS 1.0 unless it is told otherwise. TLS 1.2 is added
# where a list is set and lacks it; nothing is taken away, and a computer that follows the system's default is left alone.
$protocols = [int][System.Net.ServicePointManager]::SecurityProtocol
$tls12 = [int][System.Net.SecurityProtocolType]::Tls12
if ($protocols -ne 0 -and ($protocols -band $tls12) -eq 0) {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]($protocols -bor $tls12)
}

$uri = [System.Uri]$Service
Write-Pair 'Service' $uri.AbsoluteUri

$response = $null
$text = ''
$status = 0
$watch = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $request = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($uri)
    $request.Method = 'GET'
    $request.Timeout = 15000
    $request.ReadWriteTimeout = 15000
    $request.AllowAutoRedirect = $false
    $request.UserAgent = 'EasyRMM-script-library'
    $request.Accept = 'text/plain'
    $response = $request.GetResponse()
    $status = [int]$response.StatusCode
    # An address is at most 45 characters: read no more than a little, whatever the service sends.
    $stream = $response.GetResponseStream()
    $buffer = New-Object -TypeName byte[] -ArgumentList 512
    $filled = 0
    while ($filled -lt $buffer.Length) {
        $read = $stream.Read($buffer, $filled, $buffer.Length - $filled)
        if ($read -le 0) { break }
        $filled += $read
    }
    $text = [System.Text.Encoding]::ASCII.GetString($buffer, 0, $filled).Trim()
} catch {
    $watch.Stop()
    $why = 'the request to {0} failed ({1})' -f $uri.Host, $_.Exception.GetBaseException().GetType().Name
    $web = $_.Exception
    while ($web -and $web -isnot [System.Net.WebException]) { $web = $web.InnerException }
    if ($web) {
        # The status is the same in every language; the message is not.
        $why = switch ("$($web.Status)") {
            'NameResolutionFailure' { 'the name {0} does not resolve' -f $uri.Host }
            'ConnectFailure' { 'the connection to {0} failed' -f $uri.Host }
            'Timeout' { '{0} did not answer within 15 seconds' -f $uri.Host }
            'TrustFailure' { 'the certificate of {0} is not trusted' -f $uri.Host }
            'SecureChannelFailure' { 'no secure (TLS) connection to {0} could be made' -f $uri.Host }
            'ProxyNameResolutionFailure' { 'the name of the proxy does not resolve' }
            'ProtocolError' { '{0} answered HTTP {1}' -f $uri.Host, [int]$web.Response.StatusCode }
            default { 'the request to {0} failed ({1})' -f $uri.Host, $web.Status }
        }
        if ($web.Response) { $web.Response.Close() }
    }
    Write-Output ''
    Write-Output ('Result: the public IP address is not known: {0}.' -f $why)
    exit 1
} finally {
    if ($response) { $response.Close() }
}
$watch.Stop()
Write-Pair 'Answered in' ('{0} ms' -f $watch.ElapsedMilliseconds)

if ($status -ne 200) {
    $where = if ($status -ge 300 -and $status -lt 400) { ' (a redirect, which is not followed)' } else { '' }
    Write-Output ''
    Write-Output ('Result: the public IP address is not known: {0} answered HTTP {1}{2}.' -f $uri.Host, $status, $where)
    exit 1
}

# IPAddress.TryParse alone takes "1" for 0.0.0.1, so the shape is checked first.
$address = $null
$shaped = $text -match '^(\d{1,3}\.){3}\d{1,3}$' -or ($text -match '^[0-9A-Fa-f:.]{2,45}$' -and $text -match ':')
if (-not $shaped -or -not [System.Net.IPAddress]::TryParse($text, [ref]$address)) {
    $start = ($text -replace '[^\x20-\x7e]', ' ')
    if ($start.Length -gt 60) { $start = $start.Substring(0, 60) + '...' }
    Write-Pair 'Answer began' $start
    Write-Output ''
    Write-Output ('Result: the public IP address is not known: what {0} answered is not an IP address.' -f $uri.Host)
    exit 1
}

$family = if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { 'IPv6' } else { 'IPv4' }
Write-Pair 'Public IP address' ('{0} ({1})' -f $address, $family)
Write-Output ''
Write-Output ('Result: this computer reaches the internet from {0}.' -f $address)
exit 0
