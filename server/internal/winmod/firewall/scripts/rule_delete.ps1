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

# The one rule a write is about. With a ruleId it is the rule of that exact Name in the local (persistent) store, so a Group
# Policy copy that shares the Name is never touched; without one it is the rule of that display name, as before.
function Find-WriteRule($fn_p) {
    if ($null -ne $fn_p.PSObject.Properties['ruleId']) {
        $fn_id = [string]$fn_p.ruleId
        $fn_found = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $fn_id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $fn_id })
        if ($fn_found.Count -eq 0) {
            $fn_active = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $fn_id -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq $fn_id })
            if ($fn_active.Count -gt 0) { Stop-With 'managed_by_policy' 'Group Policy or Windows sets that rule, so it is not changed here.' }
            Stop-With 'not_found' 'No firewall rule has that name.'
        }
        if ($fn_found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
        return $fn_found[0]
    }
    $fn_found = @(Get-NetFirewallRule -DisplayName ([string]$fn_p.displayName) -ErrorAction SilentlyContinue)
    if ($fn_found.Count -eq 0) { Stop-With 'not_found' 'No firewall rule has that name.' }
    if ($fn_found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }
    return $fn_found[0]
}

# Refuses a change to a rule this module does not change (Get-RuleAccess), and a change to a rule EasyRMM did not add (that
# goes through Assert-ForeignWritable). Turning a Core Networking rule on is allowed.
function Assert-Writable($fn_rule, $fn_op) {
    $fn_acc = Get-RuleAccess $fn_rule
    if ($fn_acc.change) { Stop-With 'foreign_change' 'EasyRMM did not add that rule, so it is changed with the safe change that goes back by itself unless you keep it. Nothing was changed.' }
    if ($fn_acc.editable) { return }
    if ($fn_acc.code -eq 'core_networking' -and $fn_op -eq 'enable') { return }
    Stop-With $fn_acc.code ('That rule is read-only here. ' + $fn_acc.why + ' Nothing was changed.')
}

# The allow rules EasyRMM adds while a profile blocks outbound traffic are what keep the agents connected.
function Assert-NotGuardRule($fn_rule) {
    if ([string]$fn_rule.Group -eq 'EasyRMM-AgentGuard') {
        $fn_blocked = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object { [string]$_.DefaultOutboundAction -eq 'Block' })
        if ($fn_blocked.Count -gt 0) { Stop-With 'agent_guard_rule' 'EasyRMM keeps this rule so its agents stay connected while a firewall profile blocks outbound traffic. Allow outbound traffic on the profile first.' }
    }
}

# Whether a list of ports ("Any", "443", "80,8000-9000") holds the port.
function Test-PortListHas($fn_list, $fn_port) {
    foreach ($fn_item in @($fn_list)) {
        $fn_text = ([string]$fn_item).Trim()
        if ($fn_text -ieq 'Any' -or $fn_text -eq '*' -or $fn_text -eq '') { return $true }
        foreach ($fn_part in $fn_text.Split(',')) {
            $fn_bounds = $fn_part.Trim().Split('-')
            if ($fn_bounds.Count -eq 1 -and $fn_bounds[0] -match '^\d+$' -and [int]$fn_bounds[0] -eq $fn_port) { return $true }
            if ($fn_bounds.Count -eq 2 -and $fn_bounds[0] -match '^\d+$' -and $fn_bounds[1] -match '^\d+$' -and [int]$fn_bounds[0] -le $fn_port -and [int]$fn_bounds[1] -ge $fn_port) { return $true }
        }
    }
    return $false
}

# Turning off or deleting an enabled inbound allow rule for TCP ports while someone is connected through one of them may
# cut that session (RDP, WinRM, SSH). Refused unless the caller says it is fine.
function Assert-NoOpenSession($fn_rule, $fn_allow) {
    if ($fn_allow) { return }
    if ([string]$fn_rule.Direction -ne 'Inbound' -or [string]$fn_rule.Action -ne 'Allow' -or [string]$fn_rule.Enabled -ne 'True') { return }
    $fn_filters = @(Get-NetFirewallPortFilter -AssociatedNetFirewallRule $fn_rule)
    if ($fn_filters.Count -eq 0 -or [string]$fn_filters[0].Protocol -ine 'TCP') { return }
    $fn_ports = @($fn_filters[0].LocalPort)
    foreach ($fn_item in $fn_ports) {
        if ([string]$fn_item -ieq 'Any') { return }
    }
    foreach ($fn_c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        if ($fn_c.RemoteAddress -in @('127.0.0.1', '::1')) { continue }
        if (Test-PortListHas $fn_ports ([int]$fn_c.LocalPort)) {
            Stop-With 'session_open' ('Someone is connected to port ' + [string]$fn_c.LocalPort + ' from ' + [string]$fn_c.RemoteAddress + ' through this rule. Turning it off or deleting it may cut that connection. Nothing was changed. Confirm that the connection may be cut to go on.')
        }
    }
}

try {
    $name = [string]$p.displayName
    $found = Find-WriteRule $p
    Assert-Writable $found 'delete'
    Assert-NotGuardRule $found
    $allowCut = ($null -ne $p.PSObject.Properties['allowSessionCut'] -and [bool]$p.allowSessionCut)
    Assert-NoOpenSession $found $allowCut
    $ruleId = [string]$found.Name
    Remove-NetFirewallRule -InputObject $found
    $data = [ordered]@{ summary = 'Firewall rule deleted.'; name = $name; ruleId = $ruleId }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
