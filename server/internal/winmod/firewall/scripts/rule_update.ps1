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

# The servers the agents are connected to now: address and port of each established connection of their processes.
function Get-AgentPeers {
    $fn_peers = @()
    $fn_ids = @(Get-Process -Name 'easyrmm-agent', 'meshagent', 'EasyPatch.Agent' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    if ($fn_ids.Count -eq 0) { return $fn_peers }
    foreach ($fn_c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
        if ($fn_ids -contains [int]$fn_c.OwningProcess -and $fn_c.RemoteAddress -notin @('127.0.0.1', '::1')) {
            $fn_key = [string]$fn_c.RemoteAddress + ':' + [string]$fn_c.RemotePort
            if ($fn_peers -notcontains $fn_key) { $fn_peers += $fn_key }
        }
    }
    return $fn_peers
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

# Whether a list of addresses ("Any", "10.0.0.0/8", "203.0.113.5", a keyword such as Internet) holds the address. An IPv4
# item is compared exactly or by its prefix; anything else (a keyword, IPv6, a range) is taken as holding it.
function Test-AddressListHas($fn_list, $fn_address) {
    foreach ($fn_item in @($fn_list)) {
        $fn_text = ([string]$fn_item).Trim()
        if ($fn_text -ieq 'Any' -or $fn_text -eq '*' -or $fn_text -eq '') { return $true }
        if ($fn_text -notmatch '^\d{1,3}(\.\d{1,3}){3}(/\d{1,2}|/\d{1,3}(\.\d{1,3}){3})?$' -or $fn_address -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $true }
        $fn_bits = 32
        $fn_net = $fn_text
        if ($fn_text.Contains('/')) {
            $fn_net = $fn_text.Split('/')[0]
            $fn_mask = $fn_text.Split('/')[1]
            if ($fn_mask.Contains('.')) {
                $fn_bits = 0
                foreach ($fn_octet in $fn_mask.Split('.')) { $fn_bits += ([Convert]::ToString([int]$fn_octet, 2).ToCharArray() | Where-Object { $_ -eq '1' }).Count }
            } else {
                $fn_bits = [int]$fn_mask
            }
        }
        $fn_a = [System.Net.IPAddress]::Parse($fn_net).GetAddressBytes()
        $fn_b = [System.Net.IPAddress]::Parse($fn_address).GetAddressBytes()
        $fn_same = $true
        for ($fn_i = 0; $fn_i -lt 4 -and $fn_same; $fn_i++) {
            $fn_take = [Math]::Max(0, [Math]::Min(8, $fn_bits - 8 * $fn_i))
            if ($fn_take -gt 0) {
                $fn_m = (255 -shl (8 - $fn_take)) -band 255
                if (($fn_a[$fn_i] -band $fn_m) -ne ($fn_b[$fn_i] -band $fn_m)) { $fn_same = $false }
            }
        }
        if ($fn_same) { return $true }
    }
    return $false
}

# The rule as it would be after the change: would it stop the agents reaching the server? Windows applies a Block rule
# before any Allow rule, so only an enabled outbound Block rule can.
function Assert-NoAgentCut($fn_rule, $fn_splat) {
    $fn_direction = $(if ($fn_splat.ContainsKey('Direction')) { [string]$fn_splat['Direction'] } else { [string]$fn_rule.Direction })
    $fn_action = $(if ($fn_splat.ContainsKey('Action')) { [string]$fn_splat['Action'] } else { [string]$fn_rule.Action })
    $fn_enabled = $(if ($fn_splat.ContainsKey('Enabled')) { [string]$fn_splat['Enabled'] -eq 'True' } else { [string]$fn_rule.Enabled -eq 'True' })
    if (-not ($fn_direction -eq 'Outbound' -and $fn_action -eq 'Block' -and $fn_enabled)) { return }
    $fn_app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $fn_rule
    $fn_port = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $fn_rule
    $fn_addr = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $fn_rule
    $fn_program = $(if ($fn_splat.ContainsKey('Program')) { [string]$fn_splat['Program'] } else { [string]$fn_app.Program })
    $fn_protocol = $(if ($fn_splat.ContainsKey('Protocol')) { [string]$fn_splat['Protocol'] } else { [string]$fn_port.Protocol })
    $fn_remotePort = $(if ($fn_splat.ContainsKey('RemotePort')) { $fn_splat['RemotePort'] } else { $fn_port.RemotePort })
    $fn_remoteAddress = $(if ($fn_splat.ContainsKey('RemoteAddress')) { $fn_splat['RemoteAddress'] } else { $fn_addr.RemoteAddress })
    $fn_leaf = [System.IO.Path]::GetFileName($fn_program)
    $fn_agentProgram = ($fn_program -ieq 'Any' -or $fn_program -eq '' -or $fn_leaf -ieq 'easyrmm-agent.exe' -or $fn_leaf -ieq 'meshagent.exe' -or $fn_leaf -ieq 'EasyPatch.Agent.exe')
    if (-not ($fn_agentProgram -and ($fn_protocol -ieq 'Any' -or $fn_protocol -ieq 'TCP'))) { return }
    $fn_targets = @(Get-AgentPeers)
    if ($fn_targets.Count -eq 0) { $fn_targets = @('*:443') }
    foreach ($fn_target in $fn_targets) {
        $fn_i = $fn_target.LastIndexOf(':')
        $fn_targetAddress = $fn_target.Substring(0, $fn_i)
        $fn_targetPort = [int]$fn_target.Substring($fn_i + 1)
        if ((Test-PortListHas $fn_remotePort $fn_targetPort) -and ($fn_targetAddress -eq '*' -or (Test-AddressListHas $fn_remoteAddress $fn_targetAddress))) {
            Stop-With 'would_cut_agent' 'That change would stop the EasyRMM agents from reaching the server. Windows applies a Block rule before any allow rule. Nothing was changed. Name another program, or limit the rule to other addresses or ports.'
        }
    }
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

# The settings a rule is created or changed with, from the request into the cmdlet's parameters. Only what the request names.
function Add-RuleFields($fn_splat, $fn_p) {
    if ($null -ne $fn_p.PSObject.Properties['description']) { $fn_splat['Description'] = [string]$fn_p.description }
    if ($null -ne $fn_p.PSObject.Properties['profile']) { $fn_splat['Profile'] = ([string]$fn_p.profile).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['protocol']) { $fn_splat['Protocol'] = [string]$fn_p.protocol }
    if ($null -ne $fn_p.PSObject.Properties['localPort']) { $fn_splat['LocalPort'] = ([string]$fn_p.localPort).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['remotePort']) { $fn_splat['RemotePort'] = ([string]$fn_p.remotePort).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['program']) { $fn_splat['Program'] = [string]$fn_p.program }
    if ($null -ne $fn_p.PSObject.Properties['remoteAddress']) { $fn_splat['RemoteAddress'] = ([string]$fn_p.remoteAddress).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['localAddress']) { $fn_splat['LocalAddress'] = ([string]$fn_p.localAddress).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['service']) { $fn_splat['Service'] = [string]$fn_p.service }
    if ($null -ne $fn_p.PSObject.Properties['interfaceType']) { $fn_splat['InterfaceType'] = ([string]$fn_p.interfaceType).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['interfaceAlias']) { $fn_splat['InterfaceAlias'] = ([string]$fn_p.interfaceAlias).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['icmpType']) { $fn_splat['IcmpType'] = ([string]$fn_p.icmpType).Split(',') }
    if ($null -ne $fn_p.PSObject.Properties['edgeTraversalPolicy']) { $fn_splat['EdgeTraversalPolicy'] = [string]$fn_p.edgeTraversalPolicy }
}

try {
    $name = [string]$p.displayName
    $found = Find-WriteRule $p
    Assert-Writable $found 'update'
    Assert-NotGuardRule $found

    $splat = @{}
    $newName = $name
    if ($null -ne $p.PSObject.Properties['newDisplayName']) {
        $newName = [string]$p.newDisplayName
        if ($newName -ne [string]$found.DisplayName) {
            $clash = @(Get-NetFirewallRule -DisplayName $newName -ErrorAction SilentlyContinue)
            if ($clash.Count -gt 0) { Stop-With 'already_exists' 'A firewall rule with the new name already exists.' }
            $splat['NewDisplayName'] = $newName
        }
    }
    if ($null -ne $p.PSObject.Properties['direction']) { $splat['Direction'] = [string]$p.direction }
    if ($null -ne $p.PSObject.Properties['action']) { $splat['Action'] = [string]$p.action }
    if ($null -ne $p.PSObject.Properties['enabled']) { $splat['Enabled'] = $(if ([bool]$p.enabled) { 'True' } else { 'False' }) }
    Add-RuleFields $splat $p
    if ($splat.Count -eq 0) { Stop-With 'nothing_to_change' 'The request changes nothing.' }
    # A built-in rule's description is a resource string (@FirewallAPI.dll,-28776) that Windows supplies; it does not keep another text.
    if ($splat.ContainsKey('Description') -and ([string]$found.Description).StartsWith('@')) { Stop-With 'description_locked' "Windows supplies this rule's description; it can't be changed." }

    Assert-NoAgentCut $found $splat
    $allowCut = ($null -ne $p.PSObject.Properties['allowSessionCut'] -and [bool]$p.allowSessionCut)
    if ($splat.ContainsKey('Enabled') -and [string]$splat['Enabled'] -eq 'False') { Assert-NoOpenSession $found $allowCut }

    Set-NetFirewallRule -InputObject $found @splat
    if ($splat.ContainsKey('Description')) {
        $back = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name ([string]$found.Name) -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ieq [string]$found.Name })
        if ($back.Count -ne 1 -or [string]$back[0].Description -cne [string]$splat['Description']) { Stop-With 'command_failed' 'The computer did not keep the new description.' }
    }
    $data = [ordered]@{ summary = 'Firewall rule updated.'; name = $newName; ruleId = [string]$found.Name }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
