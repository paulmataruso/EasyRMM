Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($fn_ok, $fn_data, $fn_code, $fn_message) {
    $fn_r = [ordered]@{ ok = $fn_ok; version = $version; data = $fn_data; error = $null }
    if (-not $fn_ok) { $fn_r.error = [ordered]@{ code = $fn_code; message = $fn_message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $fn_r -Compress -Depth 8))
}
function Stop-With($fn_code, $fn_message) {
    Write-Result $false $null $fn_code $fn_message
    exit 0
}
function Get-JoinedValue($fn_v) {
    if ($null -eq $fn_v) { return '' }
    return ((@($fn_v) | ForEach-Object { [string]$_ }) -join ',')
}
function ConvertTo-RuleDto($fn_rule, $fn_port, $fn_addr, $fn_app) {
    $fn_prog = ''
    if ($null -ne $fn_app) { $fn_prog = [string]$fn_app.Program }
    $fn_desc = ''
    if ($null -ne $fn_rule.Description) { $fn_desc = [string]$fn_rule.Description }
    $fn_grp = ''
    if ($null -ne $fn_rule.Group) { $fn_grp = [string]$fn_rule.Group }
    return [ordered]@{
        name          = [string]$fn_rule.Name
        displayName   = [string]$fn_rule.DisplayName
        description   = $fn_desc
        group         = $fn_grp
        direction     = [string]$fn_rule.Direction
        action        = [string]$fn_rule.Action
        enabled       = ([string]$fn_rule.Enabled -eq 'True')
        profile       = ([string]$fn_rule.Profile).Replace(' ', '')
        protocol      = $(if ($null -ne $fn_port) { [string]$fn_port.Protocol } else { 'Any' })
        localPort     = $(if ($null -ne $fn_port) { Get-JoinedValue $fn_port.LocalPort } else { 'Any' })
        remotePort    = $(if ($null -ne $fn_port) { Get-JoinedValue $fn_port.RemotePort } else { 'Any' })
        program       = $fn_prog
        remoteAddress = $(if ($null -ne $fn_addr) { Get-JoinedValue $fn_addr.RemoteAddress } else { 'Any' })
    }
}

try {
    $name = [string]$p.displayName
    $found = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) { Stop-With 'not_found' 'No firewall rule has that name.' }
    if ($found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
    $r = $found[0]
    $pf = $r | Get-NetFirewallPortFilter
    $af = $r | Get-NetFirewallAddressFilter
    $apf = $r | Get-NetFirewallApplicationFilter
    $data = [ordered]@{ rule = (ConvertTo-RuleDto $r $pf $af $apf) }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
