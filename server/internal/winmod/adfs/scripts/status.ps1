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
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    $d = [datetime]$t
    # AD FS writes 1 January 1900 for "never".
    if ($d.Year -le 1900) { return $null }
    return $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function Get-Cut($text, $max) {
    $s = [string]$text
    if ($s.Length -gt $max) { return $s.Substring(0, $max) }
    return $s
}

function Get-CertRow($use, $primary, $thumbprint, $cert) {
    $row = [ordered]@{ use = $use; primary = [bool]$primary; thumbprint = [string]$thumbprint; subject = ''; expires = $null; newCertificateOn = $null; switchOn = $null }
    if ($null -ne $cert) {
        $row.subject = Get-Cut $cert.Subject 200
        $row.expires = Get-Utc $cert.NotAfter
    }
    return $row
}

try {
    if (-not (Get-Module -ListAvailable -Name ADFS)) {
        Write-Result $false $null 'module_missing' 'The ADFS PowerShell module is not installed on this computer.'
        exit 0
    }
    $data = [ordered]@{
        serviceState = 'absent'; account = ''; accountKind = ''
        serviceName = ''; displayName = ''; identifier = ''
        farmRole = ''; primaryServer = ''; database = ''; sqlServer = ''
        behaviorLevel = $null; nodes = @()
        autoRollover = $null; generationDays = $null; promotionDays = $null
        certificates = @(); notes = @()
    }
    $notes = New-Object System.Collections.Generic.List[string]
    $svc = Get-CimInstance Win32_Service -Filter "Name='adfssrv'"
    if ($null -ne $svc) {
        $data.serviceState = ([string]$svc.State).ToLowerInvariant()
        $data.account = [string]$svc.StartName
        $data.accountKind = if ($data.account.EndsWith('$')) { 'gmsa' } elseif ($data.account -eq 'LocalSystem' -or $data.account -like 'NT *\*') { 'builtin' } else { 'user' }
    }
    Import-Module ADFS

    try {
        $sync = Get-AdfsSyncProperties
        if ([string]$sync.Role -eq 'SecondaryComputer') {
            $data.farmRole = 'secondary'
            $data.primaryServer = [string](Get-Prop $sync 'PrimaryComputerName')
            $notes.Add('This is a secondary server. The farm settings and token certificates are read on the primary server.')
        } else {
            $data.farmRole = 'primary'
        }
    } catch { $notes.Add('The farm role could not be read.') }

    # Only the kind of database and the SQL server's name leave the computer, never the connection string.
    try {
        $cs = [string](Get-CimInstance -Namespace root/ADFS -ClassName SecurityTokenService).ConfigurationDatabaseConnectionString
        $source = [string](New-Object System.Data.SqlClient.SqlConnectionStringBuilder $cs).DataSource
        if ($source -match 'microsoft##(wid|ssee)') {
            $data.database = 'wid'
        } elseif ($source) {
            $data.database = 'sql'
            $data.sqlServer = Get-Cut $source 200
        }
    } catch { $notes.Add('The configuration database could not be read.') }

    $primary = $data.farmRole -ne 'secondary'
    if ($primary) {
        try {
            $pr = Get-AdfsProperties
            $data.serviceName = [string]$pr.HostName
            $data.displayName = Get-Cut $pr.DisplayName 200
            $data.identifier = [string]$pr.Identifier
            $data.behaviorLevel = [int]$pr.CurrentFarmBehavior
            $data.autoRollover = [bool]$pr.AutoCertificateRollover
            $data.generationDays = [int]$pr.CertificateGenerationThreshold
            $data.promotionDays = [int]$pr.CertificatePromotionThreshold
        } catch { $notes.Add('The farm settings could not be read.') }
        try {
            $data.nodes = @((Get-AdfsFarmInformation).FarmNodes | Select-Object -First 50 | ForEach-Object {
                    [ordered]@{ name = [string]$_.FQDN; primary = ([string]$_.NodeType -eq 'PrimaryComputer'); behaviorLevel = [int]$_.BehaviorLevel; heartbeat = (Get-Utc $_.HeartbeatTimestamp) }
                })
        } catch { $notes.Add('The farm members could not be read.') }
    }

    $certs = New-Object System.Collections.Generic.List[object]
    try {
        $bindings = @(Get-AdfsSslCertificate)
        if (-not $data.serviceName) {
            $named = @($bindings | Where-Object { $_.HostName -ne 'localhost' -and $_.HostName -notlike 'certauth.*' })
            if ($named.Count -gt 0) { $data.serviceName = [string]$named[0].HostName }
        }
        foreach ($hash in @($bindings | ForEach-Object { [string]$_.CertificateHash } | Sort-Object -Unique)) {
            $found = @(Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq $hash })
            $cert = if ($found.Count -gt 0) { $found[0] } else { $null }
            if ($null -eq $cert) { $notes.Add('A TLS binding names a certificate that is not in the computer''s certificate store.') }
            $certs.Add((Get-CertRow 'ssl' $true $hash $cert))
        }
    } catch { $notes.Add('The TLS certificate could not be read.') }
    if ($primary) {
        try {
            $uses = @{ 'Service-Communications' = 'service_communications'; 'Token-Signing' = 'token_signing'; 'Token-Decrypting' = 'token_decrypting' }
            foreach ($c in @(Get-AdfsCertificate)) {
                $use = $uses[[string]$c.CertificateType]
                if ($use) { $certs.Add((Get-CertRow $use $c.IsPrimary $c.Thumbprint $c.Certificate)) }
            }
        } catch { $notes.Add('The AD FS certificates could not be read.') }
    }

    # When automatic rollover will act on a token certificate: a new one is made some days before the primary one
    # expires, and becomes primary some days after it was made.
    if ($data.autoRollover) {
        foreach ($row in $certs) {
            if (-not $row.primary -or $null -eq $row.expires -or ($row.use -ne 'token_signing' -and $row.use -ne 'token_decrypting')) { continue }
            $newer = @($certs | Where-Object { $_.use -eq $row.use -and -not $_.primary -and $null -ne $_.expires -and [datetime]$_.expires -gt [datetime]$row.expires })
            $expires = ([datetime]$row.expires).ToUniversalTime()
            if ($newer.Count -eq 0) { $row.newCertificateOn = Get-Utc $expires.AddDays(-$data.generationDays) }
            $row.switchOn = Get-Utc $expires.AddDays($data.promotionDays - $data.generationDays)
        }
    }
    $data.certificates = @($certs.ToArray())
    $data.notes = @($notes.ToArray())
    Write-Result $true $data $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading AD FS failed: ' + $_.Exception.GetType().Name)
}
