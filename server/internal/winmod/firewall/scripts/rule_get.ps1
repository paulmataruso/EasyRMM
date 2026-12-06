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
    $found = @()
    if ($null -ne $p.PSObject.Properties['ruleId']) {
        # By exact Name. The local rule by default; store names the copy that Group Policy or Windows sets instead.
        $id = [string]$p.ruleId
        $store = 'Local'
        if ($null -ne $p.PSObject.Properties['store']) { $store = [string]$p.store }
        if ($store -eq 'Local') {
            $found = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $id })
        } else {
            $found = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $id -and [string]$_.PolicyStoreSourceType -eq $store })
        }
    } else {
        $found = @(Get-NetFirewallRule -DisplayName ([string]$p.displayName) -ErrorAction SilentlyContinue)
    }
    if ($found.Count -eq 0) { Stop-With 'not_found' 'No firewall rule has that name.' }
    if ($found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
    $r = $found[0]
    $none = @{}
    $data = [ordered]@{ rule = (ConvertTo-RuleDto $r (Get-RuleFilter $r $none 'port' $none) (Get-RuleFilter $r $none 'addr' $none) (Get-RuleFilter $r $none 'app' $none) (Get-RuleFilter $r $none 'svc' $none) (Get-RuleFilter $r $none 'itype' $none) (Get-RuleFilter $r $none 'ifc' $none) $true) }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
