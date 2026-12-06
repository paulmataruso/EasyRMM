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

# Who owns a rule and whether this module may change it (ADR-0101, section 3.4). A rule that Group Policy or Windows sets
# is read-only; so is Core Networking, which keeps the computer on the network. A rule that EasyRMM did not add (owner "other",
# either direction) is changed only through the foreign_* actions, which arm the three-minute revert first ("change" is true);
# the plain actions refuse it (Assert-Writable).
function Get-RuleAccess($fn_rule) {
    $fn_group = ''
    if ($null -ne $fn_rule.Group) { $fn_group = [string]$fn_rule.Group }
    $fn_store = [string]$fn_rule.PolicyStoreSourceType
    $fn_owner = 'other'
    if ($fn_group -ieq 'EasyRMM' -or $fn_group -ieq 'EasyRMM-AgentGuard') { $fn_owner = 'easyrmm' }
    $fn_edit = $true
    $fn_code = ''
    $fn_why = ''
    $fn_change = $false
    if ($fn_store -eq 'GroupPolicy') {
        $fn_owner = 'policy'
        $fn_edit = $false
        $fn_code = 'managed_by_policy'
        $fn_why = 'Set by Group Policy.'
    } elseif ($fn_store -ne 'Local') {
        $fn_owner = 'policy'
        $fn_edit = $false
        $fn_code = 'managed_by_policy'
        $fn_why = 'Set by Windows.'
    } elseif (([string]$fn_rule.Name) -like 'CoreNet-*' -or ([string]$fn_rule.DisplayGroup) -ieq 'Core Networking') {
        $fn_edit = $false
        $fn_code = 'core_networking'
        $fn_why = 'Core Networking keeps this computer on the network, so it is not changed here.'
    } elseif ($fn_owner -ne 'easyrmm') {
        $fn_change = $true
        $fn_why = 'EasyRMM did not add this rule, so a change to it goes back by itself after 3 minutes unless you keep it.'
    }
    return [ordered]@{ owner = $fn_owner; editable = $fn_edit; code = $fn_code; why = $fn_why; change = $fn_change }
}

# One rule as the console reads it. A field at its default (no service, any interface, ICMP type, local address, edge
# traversal Block) is left out, to keep a page of rules small. $fn_full adds the description.
function ConvertTo-RuleDto($fn_rule, $fn_port, $fn_addr, $fn_app, $fn_svc, $fn_itype, $fn_ifc, $fn_full) {
    $fn_acc = Get-RuleAccess $fn_rule
    $fn_prog = ''
    if ($null -ne $fn_app) { $fn_prog = [string]$fn_app.Program }
    $fn_grp = ''
    if ($null -ne $fn_rule.Group) { $fn_grp = [string]$fn_rule.Group }
    $fn_desc = ''
    if ($fn_full -and $null -ne $fn_rule.Description) { $fn_desc = [string]$fn_rule.Description }
    $fn_dto = [ordered]@{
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
        store         = [string]$fn_rule.PolicyStoreSourceType
        owner         = $fn_acc.owner
        editable      = $fn_acc.editable
    }
    if ($fn_acc.change) { $fn_dto['viaChange'] = $true }
    if ($fn_acc.why -ne '') { $fn_dto['why'] = $fn_acc.why }
    if ([string]$fn_rule.PolicyStoreSourceType -eq 'GroupPolicy') { $fn_dto['gpo'] = [string]$fn_rule.PolicyStoreSource }
    if ($null -ne $fn_addr) {
        $fn_v = Get-JoinedValue $fn_addr.LocalAddress
        if ($fn_v -ne '' -and $fn_v -ine 'Any') { $fn_dto['localAddress'] = $fn_v }
    }
    if ($null -ne $fn_svc) {
        $fn_v = [string]$fn_svc.Service
        if ($fn_v -ne '' -and $fn_v -ine 'Any') { $fn_dto['service'] = $fn_v }
    }
    if ($null -ne $fn_itype) {
        $fn_v = (Get-JoinedValue $fn_itype.InterfaceType).Replace(' ', '')
        if ($fn_v -ne '' -and $fn_v -ine 'Any') { $fn_dto['interfaceType'] = $fn_v }
    }
    if ($null -ne $fn_ifc) {
        $fn_v = Get-JoinedValue $fn_ifc.InterfaceAlias
        if ($fn_v -ne '' -and $fn_v -ine 'Any') { $fn_dto['interfaceAlias'] = $fn_v }
    }
    if ($null -ne $fn_port) {
        $fn_v = Get-JoinedValue $fn_port.IcmpType
        if ($fn_v -ne '' -and $fn_v -ine 'Any') { $fn_dto['icmpType'] = $fn_v }
    }
    $fn_edge = [string]$fn_rule.EdgeTraversalPolicy
    if ($fn_edge -ne '' -and $fn_edge -ne 'Block') { $fn_dto['edgeTraversalPolicy'] = $fn_edge }
    return $fn_dto
}

# One of a rule's filters (kind: port, addr, app, svc, itype, ifc). The bulk read of a filter is keyed by the rule's Name;
# a Name two rules share (a local rule and a Group Policy copy), or one the bulk read missed, asks the rule for its own.
function Get-RuleFilter($fn_rule, $fn_map, $fn_kind, $fn_dup) {
    $fn_key = [string]$fn_rule.Name
    if ($fn_map.ContainsKey($fn_key) -and -not $fn_dup.ContainsKey($fn_key)) { return $fn_map[$fn_key] }
    $fn_found = @()
    try {
        if ($fn_kind -eq 'port') { $fn_found = @($fn_rule | Get-NetFirewallPortFilter) }
        elseif ($fn_kind -eq 'addr') { $fn_found = @($fn_rule | Get-NetFirewallAddressFilter) }
        elseif ($fn_kind -eq 'app') { $fn_found = @($fn_rule | Get-NetFirewallApplicationFilter) }
        elseif ($fn_kind -eq 'svc') { $fn_found = @($fn_rule | Get-NetFirewallServiceFilter) }
        elseif ($fn_kind -eq 'itype') { $fn_found = @($fn_rule | Get-NetFirewallInterfaceTypeFilter) }
        else { $fn_found = @($fn_rule | Get-NetFirewallInterfaceFilter) }
    } catch {
        $fn_found = @()
    }
    if ($fn_found.Count -gt 0) { return $fn_found[0] }
    return $null
}

try {
    $fDirection = $null; $fAction = $null; $fEnabled = $null; $fProfile = $null; $fProgram = $null; $fSearch = $null
    $limit = 200
    $offset = 0
    if ($null -ne $p.PSObject.Properties['direction']) { $fDirection = [string]$p.direction }
    if ($null -ne $p.PSObject.Properties['action']) { $fAction = [string]$p.action }
    if ($null -ne $p.PSObject.Properties['enabled']) { $fEnabled = [bool]$p.enabled }
    if ($null -ne $p.PSObject.Properties['profile']) { $fProfile = [string]$p.profile }
    if ($null -ne $p.PSObject.Properties['program']) { $fProgram = [string]$p.program }
    if ($null -ne $p.PSObject.Properties['search']) { $fSearch = [string]$p.search }
    if ($null -ne $p.PSObject.Properties['limit']) { $limit = [int]$p.limit }
    if ($null -ne $p.PSObject.Properties['offset']) { $offset = [int]$p.offset }

    # What is in force: the local rules, the ones Group Policy sets and the ones Windows adds. Two rules can share a Name.
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore)
    $dup = @{}
    $seen = @{}
    foreach ($r in $rules) {
        $k = [string]$r.Name
        if ($seen.ContainsKey($k)) { $dup[$k] = $true } else { $seen[$k] = $true }
    }

    $apps = @{}
    $needApps = ($null -ne $fProgram)
    if ($needApps) { foreach ($f in @(Get-NetFirewallApplicationFilter -PolicyStore ActiveStore)) { $apps[[string]$f.InstanceID] = $f } }

    $picked = @()
    foreach ($r in $rules) {
        if ($null -ne $fDirection -and [string]$r.Direction -ne $fDirection) { continue }
        if ($null -ne $fAction -and [string]$r.Action -ne $fAction) { continue }
        if ($null -ne $fEnabled -and ([string]$r.Enabled -eq 'True') -ne $fEnabled) { continue }
        if ($null -ne $fSearch -and ([string]$r.DisplayName).IndexOf($fSearch, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $rp = ([string]$r.Profile).Replace(' ', '')
        if ($null -ne $fProfile -and $rp -ne 'Any' -and -not ($rp.Split(',') -contains $fProfile)) { continue }
        if ($needApps) {
            $apf = Get-RuleFilter $r $apps 'app' $dup
            $prog = ''
            if ($null -ne $apf) { $prog = [string]$apf.Program }
            if ($prog.IndexOf($fProgram, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        }
        $picked += $r
    }
    $picked = @($picked | Sort-Object { [string]$_.DisplayName }, { [string]$_.Name }, { [string]$_.PolicyStoreSourceType })
    $total = $picked.Count
    if ($offset -gt $total) { $offset = $total }
    if ($offset -lt 0) { $offset = 0 }
    if ($limit -lt 0) { $limit = 0 }
    $page = @($picked | Select-Object -Skip $offset -First $limit)

    $ports = @{}; $addrs = @{}; $svcs = @{}; $itypes = @{}; $ifcs = @{}
    if ($page.Count -gt 0) {
        foreach ($f in @(Get-NetFirewallPortFilter -PolicyStore ActiveStore)) { $ports[[string]$f.InstanceID] = $f }
        foreach ($f in @(Get-NetFirewallAddressFilter -PolicyStore ActiveStore)) { $addrs[[string]$f.InstanceID] = $f }
        if (-not $needApps) { foreach ($f in @(Get-NetFirewallApplicationFilter -PolicyStore ActiveStore)) { $apps[[string]$f.InstanceID] = $f } }
        foreach ($f in @(Get-NetFirewallServiceFilter -PolicyStore ActiveStore)) { $svcs[[string]$f.InstanceID] = $f }
        foreach ($f in @(Get-NetFirewallInterfaceTypeFilter -PolicyStore ActiveStore)) { $itypes[[string]$f.InstanceID] = $f }
        foreach ($f in @(Get-NetFirewallInterfaceFilter -PolicyStore ActiveStore)) { $ifcs[[string]$f.InstanceID] = $f }
    }
    $rows = @()
    foreach ($r in $page) {
        $rows += ConvertTo-RuleDto $r (Get-RuleFilter $r $ports 'port' $dup) (Get-RuleFilter $r $addrs 'addr' $dup) (Get-RuleFilter $r $apps 'app' $dup) (Get-RuleFilter $r $svcs 'svc' $dup) (Get-RuleFilter $r $itypes 'itype' $dup) (Get-RuleFilter $r $ifcs 'ifc' $dup) $false
    }
    $data = $null
    while ($true) {
        $data = [ordered]@{ total = $total; returned = $rows.Count; truncated = (($total - $offset) -gt $rows.Count); offset = $offset; rules = $rows }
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
