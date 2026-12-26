Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-Prop($o, $name) {
    if ($null -ne $o -and $null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}

# Every AD LDS instance is a service ADAM_<name>. Nothing here changes anything: registry, service state, folder sizes,
# LDAP searches and one TLS handshake, all against this computer.
$services = 'HKLM:\SYSTEM\CurrentControlSet\Services'

function Get-FolderSize([string]$path) {
    if ([string]::IsNullOrEmpty($path) -or -not (Test-Path -LiteralPath $path -PathType Container)) { return $null }
    $sum = [long]0
    foreach ($f in @(Get-ChildItem -LiteralPath $path -File -Recurse -Force -ErrorAction SilentlyContinue)) { $sum += $f.Length }
    return $sum
}

function New-Ldap([int]$port, $auth) {
    $c = New-Object System.DirectoryServices.Protocols.LdapConnection((New-Object System.DirectoryServices.Protocols.LdapDirectoryIdentifier('localhost', $port)))
    $c.SessionOptions.ProtocolVersion = 3
    $c.AuthType = $auth
    $c.Timeout = [TimeSpan]::FromSeconds(5)
    return $c
}

function Search-Ldap($c, [string]$base, [string]$ldapFilter, $scope, [string[]]$attrs) {
    $r = New-Object System.DirectoryServices.Protocols.SearchRequest($base, $ldapFilter, $scope, $attrs)
    return @($c.SendRequest($r, [TimeSpan]::FromSeconds(5)).Entries)
}

function Get-Values($entry, [string]$name) {
    if (-not $entry.Attributes.Contains($name)) { return @() }
    return @($entry.Attributes[$name].GetValues([string]))
}

# The naming contexts an instance holds, from its RootDSE, which anyone on this computer may read.
function Get-RootDse([int]$port) {
    $c = New-Ldap $port ([System.DirectoryServices.Protocols.AuthType]::Anonymous)
    try {
        $e = Search-Ldap $c '' '(objectClass=*)' ([System.DirectoryServices.Protocols.SearchScope]::Base) @('namingContexts', 'configurationNamingContext', 'schemaNamingContext', 'serverName', 'dnsHostName')
        return $e[0]
    } finally { $c.Dispose() }
}

# The other computers in the configuration set: the servers under Sites that have directory settings, except this one.
# Reading them takes rights in the instance; without them the answer is $null (not known).
function Get-Replicas([int]$port, [string]$config, [string]$self) {
    $c = New-Ldap $port ([System.DirectoryServices.Protocols.AuthType]::Negotiate)
    try {
        $sites = 'CN=Sites,' + $config
        $subtree = [System.DirectoryServices.Protocols.SearchScope]::Subtree
        $dsa = @{}
        foreach ($e in (Search-Ldap $c $sites '(objectClass=nTDSDSA)' $subtree @('cn'))) {
            $dn = $e.DistinguishedName
            $dsa[$dn.Substring($dn.IndexOf(',') + 1)] = $true
        }
        if (-not $dsa.ContainsKey($self)) { return $null }
        $names = @()
        foreach ($e in (Search-Ldap $c $sites '(objectClass=server)' $subtree @('dNSHostName', 'cn'))) {
            if (-not $dsa.ContainsKey($e.DistinguishedName) -or $e.DistinguishedName -eq $self) { continue }
            $n = @(Get-Values $e 'dnshostname') + @(Get-Values $e 'cn')
            $names += [string]$n[0]
        }
        return , @($names | Sort-Object | Select-Object -First 50)
    } catch {
        return $null
    } finally { $c.Dispose() }
}

# What the SSL port presents to a client. A port that answers but cannot finish the handshake has no usable
# certificate; a port that does not answer is not known.
function Get-SslCertificate([int]$port, [string]$hostName) {
    $out = [ordered]@{ state = 'unknown'; subject = ''; expires = $null }
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $tcp.BeginConnect('localhost', $port, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne(3000)) { return $out }
        $tcp.EndConnect($wait)
        $tcp.ReceiveTimeout = 5000
        $tcp.SendTimeout = 5000
        $accept = [System.Net.Security.RemoteCertificateValidationCallback] { $true }
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $accept)
        try {
            $ssl.AuthenticateAsClient($hostName, $null, [System.Security.Authentication.SslProtocols]::Tls12, $false)
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
            $out.state = 'present'
            $out.subject = [string]$cert.Subject
            $out.expires = $cert.NotAfter.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        } catch {
            $out.state = 'none'
        } finally { $ssl.Dispose() }
    } catch {
        $out.state = 'unknown'
    } finally { $tcp.Close() }
    return $out
}

try {
    $keys = @(Get-ChildItem -LiteralPath $services | Where-Object { $_.PSChildName -like 'ADAM_*' } | Sort-Object PSChildName)
    if ($keys.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path ([string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').SystemRoot) 'ADAM\adaminstall.exe'))) {
        Write-Result $false $null 'module_missing' 'Active Directory Lightweight Directory Services is not installed on this computer.'
        exit 0
    }
    Add-Type -AssemblyName System.DirectoryServices.Protocols
    $instances = @()
    foreach ($key in @($keys | Select-Object -First 20)) {
        $service = $key.PSChildName
        $path = Join-Path $services $service
        $params = Get-ItemProperty -LiteralPath (Join-Path $path 'Parameters') -ErrorAction SilentlyContinue
        if ($null -eq (Get-Prop $params 'Port LDAP')) { continue }
        $s = Get-Service -Name $service -ErrorAction SilentlyContinue
        $data = [string](Get-Prop $params 'DSA Working Directory')
        $log = [string](Get-Prop $params 'Database log files path')
        $item = [ordered]@{
            name           = $service.Substring(5)
            serviceState   = $(if ($null -eq $s) { 'absent' } else { ([string]$s.Status).ToLowerInvariant() })
            serviceAccount = [string](Get-Prop (Get-ItemProperty -LiteralPath $path) 'ObjectName')
            ldapPort       = [int](Get-Prop $params 'Port LDAP')
            sslPort        = [int](Get-Prop $params 'Port SSL')
            dataPath       = $data
            dataBytes      = Get-FolderSize $data
            logPath        = $log
            logBytes       = Get-FolderSize $log
            directoryRead  = 'skipped'
            partitions     = @()
            replicaRead    = 'skipped'
            replicas       = @()
            certificate    = [ordered]@{ state = 'skipped'; subject = ''; expires = $null }
        }
        if ($item.serviceState -eq 'running') {
            $hostName = [System.Net.Dns]::GetHostName()
            try {
                $root = Get-RootDse $item.ldapPort
                $config = [string]@(Get-Values $root 'configurationnamingcontext')[0]
                $schema = [string]@(Get-Values $root 'schemanamingcontext')[0]
                $item.partitions = @(Get-Values $root 'namingcontexts' | Where-Object { $_ -ne $config -and $_ -ne $schema } | Select-Object -First 50)
                $item.directoryRead = 'ok'
                $dns = @(Get-Values $root 'dnshostname')
                if ($dns.Count -gt 0) { $hostName = [string]$dns[0] }
                $replicas = Get-Replicas $item.ldapPort $config ([string]@(Get-Values $root 'servername')[0])
                if ($null -eq $replicas) {
                    $item.replicaRead = 'unreadable'
                } else {
                    $item.replicaRead = 'ok'
                    $item.replicas = @($replicas)
                }
            } catch {
                $item.directoryRead = 'failed'
            }
            $item.certificate = Get-SslCertificate $item.sslPort $hostName
        }
        $instances += $item
    }
    Write-Result $true ([ordered]@{ instances = @($instances); truncated = ($keys.Count -gt 20) }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the AD LDS instances failed: ' + $_.Exception.GetType().Name)
}
