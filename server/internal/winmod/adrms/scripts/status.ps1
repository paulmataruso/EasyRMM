Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
# Read-only (ADR-0140): nothing here changes the server. The PSDrive below is the AD RMS administration provider, used
# only to read.

function Get-Text($value) {
    if ($null -eq $value) { return '' }
    return [string]$value
}
function Get-Short([string]$text) {
    $one = ($text -replace '\s+', ' ').Trim()
    if ($one.Length -gt 600) { return $one.Substring(0, 600) + '...' }
    return $one
}
function Get-Events {
    $list = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Active Directory Rights Management Services'; Level = 1, 2, 3 } -MaxEvents 20)
    } catch {
        if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { throw }
        $found = @()
    }
    foreach ($e in $found) {
        $level = 'warning'
        if ($e.Level -lt 3) { $level = 'error' }
        $list += [ordered]@{ time = $e.TimeCreated.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); id = [int]$e.Id; level = $level; message = (Get-Short (Get-Text $e.Message)) }
    }
    return $list
}

# The URLs, servers, database and service connection point, from the AD RMS administration provider. It reads the
# cluster through its own web site, so it is tried over http and then https.
function Get-Cluster {
    Import-Module AdRmsAdmin
    $root = 'http://localhost'
    try { $null = New-PSDrive -Scope Global -Name RmsRead -PSProvider AdRmsAdmin -Root $root }
    catch {
        # The http error says what is wrong; the https attempt's error would only say there is no certificate.
        $first = $_
        try { $null = New-PSDrive -Scope Global -Name RmsRead -PSProvider AdRmsAdmin -Root 'https://localhost' }
        catch { throw $first }
    }
    $found = @{}
    foreach ($item in @(Get-ItemProperty -Path 'RmsRead:\')) { $found[[string]$item.Name] = $item.Value }
    return $found
}
# Only the server's name is taken from the connection string; the rest of it never leaves this function.
function Get-Database([string]$connection) {
    $source = (New-Object System.Data.SqlClient.SqlConnectionStringBuilder($connection)).DataSource
    if ($source -match 'MICROSOFT##(WID|SSEE)') { return [ordered]@{ kind = 'wid'; server = '' } }
    return [ordered]@{ kind = 'sql'; server = ($source -replace '^(np|tcp):', '') }
}
# When the server licensor certificate ends: the latest UNTIL of the rights it grants, in the database's own copy.
function Get-CertificateEnd([string]$connection) {
    $link = New-Object System.Data.SqlClient.SqlConnection($connection)
    try {
        $link.Open()
        $query = $link.CreateCommand()
        $query.CommandText = 'select x.s_Certificate from DRMS_LicensorCertificate l join DRMS_XrML_Certificate x on x.i_CertificateID = l.i_CertificateID'
        $text = [string]$query.ExecuteScalar()
    } finally { $link.Close() }
    $ends = @([regex]::Matches($text, '<UNTIL>(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})</UNTIL>') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
    if ($ends.Count -eq 0) { return $null }
    return $ends[-1] + ':00Z'
}
function Get-RoleServices {
    $list = @()
    foreach ($name in 'W3SVC', 'MSMQ', 'MSSQL$MICROSOFT##WID') {
        $found = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($null -eq $found) { continue }
        $list += [ordered]@{ name = [string]$found.Name; displayName = [string]$found.DisplayName; state = [string]$found.Status; startType = [string]$found.StartType }
    }
    return $list
}

try {
    $WarningPreference = 'SilentlyContinue'
    $installed = @(Get-CimInstance -ClassName Win32_ServerFeature -Filter 'ID=253').Count -gt 0
    if (-not $installed) {
        Write-Result $false $null 'role_missing' 'The AD RMS server role is not installed on this computer.'
        exit 0
    }
    $key = 'HKLM:\SOFTWARE\Microsoft\DRMS\ConnectionString'
    if (-not (Test-Path -LiteralPath $key)) {
        Write-Result $true ([ordered]@{ configured = $false }) $null $null
        exit 0
    }
    $connection = [string](Get-ItemProperty -LiteralPath $key).ConfigDatabaseConnectionString
    $notes = @()

    $cluster = @{}
    try { $cluster = Get-Cluster }
    catch { $notes += ('The cluster addresses could not be read from AD RMS: ' + (Get-Short $_.Exception.Message)) }
    $scp = $null
    $servers = @()
    if ($cluster.Count -gt 0) {
        $scp = -not [string]::IsNullOrEmpty((Get-Text $cluster['ScpUrl']))
        $servers = @((Get-Text $cluster['ClusterServerList']) -split '[,;\s]+' | Where-Object { $_ })
    }

    $database = [ordered]@{ kind = ''; server = '' }
    try { $database = Get-Database $connection }
    catch { $notes += 'Where the database is could not be read.' }
    $ends = $null
    try { $ends = Get-CertificateEnd $connection }
    catch { $notes += 'The server licensor certificate could not be read from the database.' }

    $pool = [ordered]@{ name = '_DRMSAppPool1'; state = '' }
    try {
        Import-Module WebAdministration
        if (Test-Path -LiteralPath ('IIS:\AppPools\' + $pool.name)) { $pool.state = [string](Get-WebAppPoolState -Name $pool.name).Value }
    } catch { $notes += ('The application pool could not be read: ' + (Get-Short $_.Exception.Message)) }

    $events = @()
    try { $events = @(Get-Events) }
    catch { $notes += ('The event log could not be read: ' + (Get-Short $_.Exception.Message)) }

    $data = [ordered]@{
        configured               = $true
        intranetLicensingUrl     = (Get-Text $cluster['IntranetLicensingUrl'])
        intranetCertificationUrl = (Get-Text $cluster['IntranetCertificationUrl'])
        extranetLicensingUrl     = (Get-Text $cluster['ExtranetLicensingUrl'])
        extranetCertificationUrl = (Get-Text $cluster['ExtranetCertificationUrl'])
        scpRegistered            = $scp
        servers                  = @($servers)
        database                 = $database
        certificate              = [ordered]@{ name = (Get-Text $cluster['SvrLicCertFriendlyName']); expiresAt = $ends }
        appPool                  = $pool
        services                 = @(Get-RoleServices)
        events                   = @($events)
        notes                    = @($notes)
    }
    Write-Result $true $data $null $null
} catch {
    Write-Result $false $null 'command_failed' ('AD RMS could not be read: ' + (Get-Short $_.Exception.Message))
}
