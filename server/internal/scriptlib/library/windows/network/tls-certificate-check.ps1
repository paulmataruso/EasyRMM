<#
.SYNOPSIS
Connects to a server with TLS and shows its certificate; fails when it is expired, ends soon, or is not trusted.

.DESCRIPTION
EasyRMM built-in script win.network.tls-certificate-check. Read-only.
Exit code 0: the certificate is for the name, chains to a root this computer trusts and has at least MinDays left.
Exit code 1: it is not, it has expired or ends within MinDays, or no TLS connection could be made.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$ComputerName,

    [ValidateRange(1, 65535)]
    [int]$Port = 443,

    [ValidateRange(0, 3650)]
    [int]$MinDays = 14
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    $label = $Name + ':'
    foreach ($item in @($Value)) {
        Write-Output ('{0,-13} {1}' -f $label, $item)
        $label = ''
    }
}

# A TCP connection to the first of the addresses that answers, each with a time limit of its own.
function Connect-Tcp {
    param([System.Net.IPAddress[]]$Addresses, [int]$Port, [int]$TimeoutMs)
    foreach ($address in $Addresses) {
        $client = New-Object -TypeName System.Net.Sockets.TcpClient -ArgumentList $address.AddressFamily
        try {
            $pending = $client.BeginConnect($address, $Port, $null, $null)
            if ($pending.AsyncWaitHandle.WaitOne($TimeoutMs)) {
                $client.EndConnect($pending)
                return [pscustomobject]@{ Client = $client; Address = $address }
            }
        } catch {
            $null = $_
        }
        $client.Close()
    }
    $null
}

# What the server showed is kept by the handshake itself. It is let through here whatever its faults, so that the
# certificate can be shown and judged below; nothing is sent over the connection afterwards.
$script:Faults = [System.Net.Security.SslPolicyErrors]::None
$script:ChainFaults = @()
$script:ChainNames = @()
$keep = [System.Net.Security.RemoteCertificateValidationCallback] {
    param($origin, $certificate, $chain, $faults)
    $script:Faults = $faults
    if ($chain) {
        $script:ChainFaults = @($chain.ChainStatus | ForEach-Object { "$($_.Status)" })
        $script:ChainNames = @($chain.ChainElements | ForEach-Object { $_.Certificate.Subject })
    }
    $true
}

$literal = $null
if ([System.Net.IPAddress]::TryParse($ComputerName, [ref]$literal) -and ($ComputerName -match '^(\d{1,3}\.){3}\d{1,3}$' -or $ComputerName -match ':')) {
    $addresses = @($literal)
} else {
    try {
        $addresses = @([System.Net.Dns]::GetHostAddresses($ComputerName) | Select-Object -First 4)
    } catch {
        $addresses = @()
    }
    if ($addresses.Count -eq 0) {
        Write-Output ('Result: the name {0} does not resolve to an address.' -f $ComputerName)
        exit 1
    }
}

# The versions of TLS are left to Windows to choose (0). A .NET Framework older than 4.7 does not know that
# choice and is given TLS 1.0 to 1.2 by name (4032) instead.
$certificate = $null
$protocol = ''
$peer = ''
$failure = ''
foreach ($versions in 0, 4032) {
    $connection = Connect-Tcp -Addresses $addresses -Port $Port -TimeoutMs 10000
    if (-not $connection) {
        $failure = 'no TCP connection could be made to port {0}' -f $Port
        break
    }
    $peer = "$($connection.Address)"
    $retry = $false
    $ssl = $null
    try {
        $stream = $connection.Client.GetStream()
        $stream.ReadTimeout = 15000
        $stream.WriteTimeout = 15000
        $ssl = New-Object -TypeName System.Net.Security.SslStream -ArgumentList $stream, $false, $keep
        $ssl.AuthenticateAsClient($ComputerName, $null, [System.Security.Authentication.SslProtocols]$versions, $false)
        if ($ssl.RemoteCertificate) {
            $certificate = New-Object -TypeName System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $ssl.RemoteCertificate
        }
        $protocol = "$($ssl.SslProtocol)"
        $failure = ''
    } catch {
        $inner = $_.Exception.GetBaseException()
        if ($versions -eq 0 -and $inner -is [System.ArgumentException]) {
            $retry = $true
        } elseif ($inner -is [System.IO.IOException] -or $inner -is [System.Net.Sockets.SocketException]) {
            $failure = 'the server did not answer with TLS (it closed the connection or stayed silent), so this is probably not a TLS port'
        } else {
            $failure = 'the TLS handshake failed: {0}' -f $inner.Message
        }
    } finally {
        if ($ssl) { $ssl.Dispose() }
        $connection.Client.Close()
    }
    if (-not $retry) { break }
}

Write-Pair 'Server' ('{0}, port {1}{2}' -f $ComputerName, $Port, $(if ($peer -and $peer -ne $ComputerName) { ' (at {0})' -f $peer } else { '' }))
if ($failure -or -not $certificate) {
    if (-not $failure) { $failure = 'the server showed no certificate' }
    Write-Output ''
    Write-Output ('Result: the certificate of {0}:{1} could not be checked: {2}.' -f $ComputerName, $Port, ($failure.TrimEnd('.')))
    exit 1
}

# The names the certificate is for: PowerShell reads them out of it; the subject's own name is among them.
$names = @()
try { $names = @($certificate.DnsNameList | ForEach-Object { "$_" } | Where-Object { $_ } | Select-Object -Unique) } catch { $names = @() }
# A certificate can also be for addresses. Windows prints those as "label=value" with the label in its own
# language, so only the values are read, and only those that are addresses.
$alternative = $certificate.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
if ($alternative) {
    foreach ($entry in @($alternative.Format($true) -split "\r?\n")) {
        $value = ($entry -replace '^[^=]*=', '').Trim()
        $parsed = $null
        if ($value -and ($value -match '^(\d{1,3}\.){3}\d{1,3}$' -or $value -match ':') -and [System.Net.IPAddress]::TryParse($value, [ref]$parsed)) {
            if ($names -notcontains "$parsed") { $names += "$parsed" }
        }
    }
}
$now = Get-Date
$daysLeft = [int][math]::Floor(($certificate.NotAfter - $now).TotalDays)
$protocolName = switch ($protocol) {
    'Ssl3' { 'SSL 3.0 (obsolete)' }
    'Tls' { 'TLS 1.0 (obsolete)' }
    'Tls11' { 'TLS 1.1 (obsolete)' }
    'Tls12' { 'TLS 1.2' }
    'Tls13' { 'TLS 1.3' }
    default { $protocol }
}

Write-Pair 'Subject' $certificate.Subject
if ($names.Count -gt 20) {
    Write-Pair 'Names' (@($names | Select-Object -First 20) + ('... and {0} more' -f ($names.Count - 20)))
} else {
    Write-Pair 'Names' $(if ($names.Count -gt 0) { $names } else { 'none' })
}
Write-Pair 'Issuer' $certificate.Issuer
Write-Pair 'Valid from' $certificate.NotBefore.ToString('yyyy-MM-dd HH:mm')
Write-Pair 'Valid to' ('{0} ({1})' -f $certificate.NotAfter.ToString('yyyy-MM-dd HH:mm'), $(if ($daysLeft -lt 0) { 'expired {0} days ago' -f (-1 * $daysLeft) } else { '{0} days left' -f $daysLeft }))
Write-Pair 'Thumbprint' $certificate.Thumbprint
Write-Pair 'Signed with' $certificate.SignatureAlgorithm.FriendlyName
Write-Pair 'Protocol' $protocolName
if ($script:ChainNames.Count -gt 1) {
    Write-Pair 'Chain' $script:ChainNames
}
Write-Output ''

# The faults, by their flags: these are the same in every language.
$problems = @()
if ($now -gt $certificate.NotAfter) {
    $problems += 'it expired on {0}' -f $certificate.NotAfter.ToString('yyyy-MM-dd')
} elseif (($certificate.NotAfter - $now).TotalDays -lt $MinDays) {
    $problems += 'it ends in {0} days, on {1}, which is sooner than the {2} days asked for' -f $daysLeft, $certificate.NotAfter.ToString('yyyy-MM-dd'), $MinDays
}
if ($now -lt $certificate.NotBefore) { $problems += 'it is not valid before {0}' -f $certificate.NotBefore.ToString('yyyy-MM-dd') }
if (($script:Faults -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch) -ne 0) {
    $problems += 'it is not for the name {0}' -f $ComputerName
}
if (($script:Faults -band [System.Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors) -ne 0) {
    $told = $false
    foreach ($fault in @($script:ChainFaults | Select-Object -Unique)) {
        switch ($fault) {
            'UntrustedRoot' { $problems += 'it does not chain to a root this computer trusts'; $told = $true }
            'PartialChain' { $problems += 'its chain is not complete: the server does not send an intermediate certificate, or its issuer is unknown here'; $told = $true }
            'Revoked' { $problems += 'it was revoked'; $told = $true }
            'NotSignatureValid' { $problems += 'a signature in its chain is not valid'; $told = $true }
            'NotValidForUsage' { $problems += 'it is not meant for a server'; $told = $true }
            # Its dates are judged above; a chain certificate that is out of date shows up here as well.
            'NotTimeValid' { if ($problems.Count -eq 0) { $problems += 'a certificate in its chain is out of date' }; $told = $true }
            'NoError' { }
            default { $problems += 'its chain has a fault ({0})' -f $fault; $told = $true }
        }
    }
    if (-not $told) { $problems += 'its chain could not be checked' }
}

if ($problems.Count -gt 0) {
    Write-Output ('Result: the certificate of {0}:{1} is NOT in order: {2}.' -f $ComputerName, $Port, ($problems -join '; '))
    exit 1
}
Write-Output ('Result: the certificate of {0}:{1} is in order: it is for the name, trusted by this computer, and has {2} days left (until {3}).' -f $ComputerName, $Port, $daysLeft, $certificate.NotAfter.ToString('yyyy-MM-dd'))
exit 0
