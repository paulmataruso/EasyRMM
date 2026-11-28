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
    $fn_grp = ''
    if ($null -ne $fn_rule.Group) { $fn_grp = [string]$fn_rule.Group }
    return [ordered]@{
        name          = [string]$fn_rule.Name
        displayName   = [string]$fn_rule.DisplayName
        description   = ''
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
    $fDirection = $null; $fAction = $null; $fEnabled = $null; $fProfile = $null; $fProgram = $null; $fSearch = $null
    $limit = 200
    if ($null -ne $p.PSObject.Properties['direction']) { $fDirection = [string]$p.direction }
    if ($null -ne $p.PSObject.Properties['action']) { $fAction = [string]$p.action }
    if ($null -ne $p.PSObject.Properties['enabled']) { $fEnabled = [bool]$p.enabled }
    if ($null -ne $p.PSObject.Properties['profile']) { $fProfile = [string]$p.profile }
    if ($null -ne $p.PSObject.Properties['program']) { $fProgram = [string]$p.program }
    if ($null -ne $p.PSObject.Properties['search']) { $fSearch = [string]$p.search }
    if ($null -ne $p.PSObject.Properties['limit']) { $limit = [int]$p.limit }

    $rules = @(Get-NetFirewallRule)
    $ports = @{}
    $addrs = @{}
    $apps = @{}
    foreach ($f in @(Get-NetFirewallPortFilter)) { $ports[[string]$f.InstanceID] = $f }
    foreach ($f in @(Get-NetFirewallAddressFilter)) { $addrs[[string]$f.InstanceID] = $f }
    foreach ($f in @(Get-NetFirewallApplicationFilter)) { $apps[[string]$f.InstanceID] = $f }
    # The filters are keyed by the rule's name; when they are not, ask each rule for its own.
    $perRule = ($rules.Count -gt 0 -and $ports.Count -gt 0 -and -not $ports.ContainsKey([string]$rules[0].Name))

    $rows = @()
    foreach ($r in $rules) {
        if ($null -ne $fDirection -and [string]$r.Direction -ne $fDirection) { continue }
        if ($null -ne $fAction -and [string]$r.Action -ne $fAction) { continue }
        if ($null -ne $fEnabled -and ([string]$r.Enabled -eq 'True') -ne $fEnabled) { continue }
        if ($null -ne $fSearch -and ([string]$r.DisplayName).IndexOf($fSearch, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $rp = ([string]$r.Profile).Replace(' ', '')
        if ($null -ne $fProfile -and $rp -ne 'Any' -and -not ($rp.Split(',') -contains $fProfile)) { continue }
        $key = [string]$r.Name
        if ($perRule) {
            $pf = $r | Get-NetFirewallPortFilter
            $af = $r | Get-NetFirewallAddressFilter
            $apf = $r | Get-NetFirewallApplicationFilter
        } else {
            $pf = $ports[$key]
            $af = $addrs[$key]
            $apf = $apps[$key]
        }
        $dto = ConvertTo-RuleDto $r $pf $af $apf
        if ($null -ne $fProgram -and $dto.program.IndexOf($fProgram, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $rows += $dto
    }
    $rows = @($rows | Sort-Object { $_.displayName })
    $total = $rows.Count
    if ($rows.Count -gt $limit) { $rows = @($rows[0..($limit - 1)]) }
    $data = $null
    while ($true) {
        $data = [ordered]@{ total = $total; returned = $rows.Count; truncated = ($rows.Count -lt $total); rules = $rows }
        $json = ConvertTo-Json -InputObject $data -Compress -Depth 6
        if ($json.Length -le 48000 -or $rows.Count -le 1) { break }
        $keep = [int][Math]::Floor($rows.Count * 0.9)
        if ($keep -lt 1) { $keep = 1 }
        $rows = @($rows[0..($keep - 1)])
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
