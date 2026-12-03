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
function Get-Minutes($t) {
    if ($null -eq $t) { return $null }
    return [int][math]::Round(([timespan]$t).TotalMinutes)
}

try {
    if (-not (Get-Module -ListAvailable -Name DhcpServer)) {
        Write-Result $false $null 'module_missing' 'The DhcpServer PowerShell module is not installed on this computer.'
        exit 0
    }
    Import-Module DhcpServer
    $rows = New-Object System.Collections.Generic.List[object]
    # A computer that has no relationship answers with an error, not an empty list.
    $found = @(Get-DhcpServerv4Failover -ErrorAction SilentlyContinue)
    foreach ($f in $found) {
        if ($null -eq $f) { continue }
        $rows.Add([ordered]@{
            name              = [string](Get-Prop $f 'Name')
            mode              = [string](Get-Prop $f 'Mode')
            state             = [string](Get-Prop $f 'State')
            primaryServer     = [string](Get-Prop $f 'PrimaryServerName')
            secondaryServer   = [string](Get-Prop $f 'SecondaryServerName')
            partnerServer     = [string](Get-Prop $f 'PartnerServer')
            serverRole        = [string](Get-Prop $f 'ServerRole')
            loadBalancePercent = Get-Prop $f 'LoadBalancePercent'
            reservePercent    = Get-Prop $f 'ReservePercent'
            maxClientLeadMinutes = Get-Minutes (Get-Prop $f 'MaxClientLeadTime')
            autoStateTransition = [bool](Get-Prop $f 'AutoStateTransition')
            authenticated     = [bool](Get-Prop $f 'EnableAuth')
            scopeIds          = @(@(Get-Prop $f 'ScopeId') | Where-Object { $null -ne $_ } | ForEach-Object { $_.IPAddressToString } | Select-Object -First 500)
        })
    }
    Write-Result $true ([ordered]@{ relationships = $rows.ToArray() }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the DHCP failover relationships failed: ' + $_.Exception.GetType().Name)
}
