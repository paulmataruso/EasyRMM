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
function Get-ServiceState([string]$name) {
    $s = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($null -eq $s) { return 'absent' }
    return ([string]$s.Status).ToLowerInvariant()
}
function Get-NextOffset($fx_off, $fx_count, $fx_total) {
    if ($fx_off + $fx_count -lt $fx_total) { return $fx_off + $fx_count }
    return $null
}
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    return ([datetime]$t).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

try {
    if (-not (Get-Module -ListAvailable -Name DnsServer)) {
        Write-Result $false $null 'module_missing' 'The DnsServer PowerShell module is not installed on this computer.'
        exit 0
    }
    Import-Module DnsServer
    $zone = [string](Get-Prop $p 'zone')
    $scope = [string](Get-Prop $p 'scope')
    $z = Get-DnsServerZone -Name $zone -ErrorAction SilentlyContinue
    if ($null -eq $z) { Write-Result $false $null 'zone_not_found' 'There is no zone of this name on this server.'; exit 0 }
    if (-not [bool]$z.IsDsIntegrated -or [string]$z.ZoneType -ne 'Primary') { Write-Result $false $null 'not_ad_zone' 'Only a primary zone stored in Active Directory has a replication scope.'; exit 0 }
    $name = [string]$z.ZoneName
    if ($name -like '_msdcs.*' -or $name -like 'DomainDnsZones.*' -or $name -like 'ForestDnsZones.*') { Write-Result $false $null 'protected_zone' 'This zone holds what Active Directory needs to find its domain controllers; this console does not change it.'; exit 0 }
    $map = @{ domain = 'Domain'; forest = 'Forest'; legacy = 'Legacy' }
    Set-DnsServerPrimaryZone -Name $zone -ReplicationScope $map[$scope]
    Write-Result $true ([ordered]@{ count = 1 }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing the replication scope failed: ' + $_.Exception.GetType().Name)
}
