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

function Get-Flag($o, $name) { return [bool](Get-Prop $o $name) }

# Convert-Zone reads one zone. Which properties a zone has depends on its kind: a stub, a
# conditional forwarder or a secondary zone has no IsSigned, DynamicUpdate or AgingEnabled, and a
# file-backed zone has no ReplicationScope. Every read goes through Get-Prop so an absent
# property is empty or false, never an error.
function Convert-Zone($fx_z) {
    $fx_ds = Get-Flag $fx_z 'IsDsIntegrated'
    $fx_scope = ''
    if ($fx_ds) { $fx_scope = ([string](Get-Prop $fx_z 'ReplicationScope')).ToLowerInvariant() }
    return [ordered]@{
        name            = [string](Get-Prop $fx_z 'ZoneName')
        type            = ([string](Get-Prop $fx_z 'ZoneType')).ToLowerInvariant()
        adIntegrated    = $fx_ds
        replicationScope = $fx_scope
        dynamicUpdate   = [string](Get-Prop $fx_z 'DynamicUpdate')
        reverse         = Get-Flag $fx_z 'IsReverseLookupZone'
        paused          = Get-Flag $fx_z 'IsPaused'
        shutdown        = Get-Flag $fx_z 'IsShutdown'
        signed          = Get-Flag $fx_z 'IsSigned'
        agingEnabled    = Get-Flag $fx_z 'AgingEnabled'
        note            = ''
    }
}

# Convert-ZoneSafe never throws: a zone that cannot be read in full is still listed, with what
# is known and the reason in note.
function Convert-ZoneSafe($fx_z) {
    try { return Convert-Zone $fx_z }
    catch {
        $fx_why = $_.Exception.GetType().Name
        $fx_name = ''
        $fx_type = ''
        try { $fx_name = [string]$fx_z.ZoneName; $fx_type = ([string]$fx_z.ZoneType).ToLowerInvariant() } catch { $null = $_ }
        return [ordered]@{
            name = $fx_name; type = $fx_type; adIntegrated = $false; replicationScope = ''
            dynamicUpdate = ''; reverse = $false; paused = $false; shutdown = $false
            signed = $false; agingEnabled = $false
            note = ('Some details could not be read (' + $fx_why + ').')
        }
    }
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
    $row = Convert-ZoneSafe $z
    $row.secondaryServers = @(@(Get-Prop $z 'SecondaryServers') | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [string]$_ })
    $row.notifyServers = @(@(Get-Prop $z 'NotifyServers') | Where-Object { $null -ne $_ -and "$_" -ne '' } | ForEach-Object { [string]$_ })
    $row.transfer = [string](Get-Prop $z 'SecureSecondaries')
    $row.notify = [string](Get-Prop $z 'Notify')
    $row.zoneFile = [string](Get-Prop $z 'ZoneFile')
    Write-Result $true $row $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the DNS zone failed: ' + $_.Exception.GetType().Name)
}
