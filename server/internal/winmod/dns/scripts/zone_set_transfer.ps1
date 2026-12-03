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
    if ($null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-AddressList([string]$text) {
    return @($text.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | ForEach-Object { [System.Net.IPAddress]::Parse($_) })
}

try {
    if (-not (Get-Module -ListAvailable -Name DnsServer)) {
        Write-Result $false $null 'module_missing' 'The DnsServer PowerShell module is not installed on this computer.'
        exit 0
    }
    Import-Module DnsServer
    $zone = [string](Get-Prop $p 'zone')
    $z = Get-DnsServerZone -Name $zone -ErrorAction SilentlyContinue
    if ($null -eq $z) { Write-Result $false $null 'zone_not_found' 'There is no zone of this name on this server.'; exit 0 }
    if ([string]$z.ZoneType -ne 'Primary') { Write-Result $false $null 'not_primary' 'Only a primary zone has transfer settings.'; exit 0 }
    $transfer = [string](Get-Prop $p 'transfer')
    $notify = [string](Get-Prop $p 'notify')
    $servers = Get-AddressList ([string](Get-Prop $p 'servers'))
    $q = @{ Name = $zone }
    switch ($transfer) {
        'none' { $q['SecureSecondaries'] = 'NoTransfer' }
        'name_servers' { $q['SecureSecondaries'] = 'TransferToZoneNameServer' }
        'listed' { $q['SecureSecondaries'] = 'TransferToSecureServers'; $q['SecondaryServers'] = $servers }
    }
    switch ($notify) {
        'none' { $q['Notify'] = 'NoNotify' }
        'name_servers' { $q['Notify'] = 'Notify' }
        'listed' { $q['Notify'] = 'NotifyServers'; $q['NotifyServers'] = $servers }
    }
    Set-DnsServerPrimaryZone @q
    Write-Result $true ([ordered]@{ count = 1 }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing the zone transfer settings failed: ' + $_.Exception.GetType().Name)
}
