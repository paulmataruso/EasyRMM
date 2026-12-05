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

# Where the EasyRMM agent, the EasyPatch agent and MeshAgent are connected now: "address:port" of each established
# connection of their processes.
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

try {
    $name = [string]$p.displayName
    $found = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
    if ($found.Count -eq 0) { Stop-With 'not_found' 'No firewall rule has that name.' }
    if ($found.Count -gt 1) { Stop-With 'ambiguous' 'More than one firewall rule has that name.' }

    # The allow rules EasyRMM adds while a profile blocks outbound traffic are what keep the agents connected.
    if ([string]$found[0].Group -eq 'EasyRMM-AgentGuard') {
        $blocked = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object { [string]$_.DefaultOutboundAction -eq 'Block' })
        if ($blocked.Count -gt 0) { Stop-With 'agent_guard_rule' 'EasyRMM keeps this rule so its agents stay connected while a firewall profile blocks outbound traffic. Allow outbound traffic on the profile first.' }
    }

    $splat = @{}
    $newName = $name
    if ($null -ne $p.PSObject.Properties['newDisplayName']) {
        $newName = [string]$p.newDisplayName
        if ($newName -ne $name) {
            $clash = @(Get-NetFirewallRule -DisplayName $newName -ErrorAction SilentlyContinue)
            if ($clash.Count -gt 0) { Stop-With 'already_exists' 'A firewall rule with the new name already exists.' }
            $splat['NewDisplayName'] = $newName
        }
    }
    if ($null -ne $p.PSObject.Properties['direction']) { $splat['Direction'] = [string]$p.direction }
    if ($null -ne $p.PSObject.Properties['action']) { $splat['Action'] = [string]$p.action }
    if ($null -ne $p.PSObject.Properties['enabled']) { $splat['Enabled'] = $(if ([bool]$p.enabled) { 'True' } else { 'False' }) }
    if ($null -ne $p.PSObject.Properties['description']) { $splat['Description'] = [string]$p.description }
    if ($null -ne $p.PSObject.Properties['profile']) { $splat['Profile'] = ([string]$p.profile).Split(',') }
    if ($null -ne $p.PSObject.Properties['protocol']) { $splat['Protocol'] = [string]$p.protocol }
    if ($null -ne $p.PSObject.Properties['localPort']) { $splat['LocalPort'] = ([string]$p.localPort).Split(',') }
    if ($null -ne $p.PSObject.Properties['remotePort']) { $splat['RemotePort'] = ([string]$p.remotePort).Split(',') }
    if ($null -ne $p.PSObject.Properties['program']) { $splat['Program'] = [string]$p.program }
    if ($null -ne $p.PSObject.Properties['remoteAddress']) { $splat['RemoteAddress'] = ([string]$p.remoteAddress).Split(',') }
    if ($splat.Count -eq 0) { Stop-With 'nothing_to_change' 'The request changes nothing.' }

    # The rule as it would be after the change: would it stop the agents reaching the server? Windows applies a Block rule
    # before any Allow rule, so only an enabled outbound Block rule can.
    $direction = $(if ($splat.ContainsKey('Direction')) { [string]$splat['Direction'] } else { [string]$found[0].Direction })
    $action = $(if ($splat.ContainsKey('Action')) { [string]$splat['Action'] } else { [string]$found[0].Action })
    $enabled = $(if ($splat.ContainsKey('Enabled')) { [string]$splat['Enabled'] -eq 'True' } else { [string]$found[0].Enabled -eq 'True' })
    if ($direction -eq 'Outbound' -and $action -eq 'Block' -and $enabled) {
        $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $found[0]
        $port = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $found[0]
        $addr = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $found[0]
        $program = $(if ($splat.ContainsKey('Program')) { [string]$splat['Program'] } else { [string]$app.Program })
        $protocol = $(if ($splat.ContainsKey('Protocol')) { [string]$splat['Protocol'] } else { [string]$port.Protocol })
        $remotePort = $(if ($splat.ContainsKey('RemotePort')) { $splat['RemotePort'] } else { $port.RemotePort })
        $remoteAddress = $(if ($splat.ContainsKey('RemoteAddress')) { $splat['RemoteAddress'] } else { $addr.RemoteAddress })
        $leaf = [System.IO.Path]::GetFileName($program)
        $agentProgram = ($program -ieq 'Any' -or $program -eq '' -or $leaf -ieq 'easyrmm-agent.exe' -or $leaf -ieq 'meshagent.exe' -or $leaf -ieq 'EasyPatch.Agent.exe')
        if ($agentProgram -and ($protocol -ieq 'Any' -or $protocol -ieq 'TCP')) {
            $targets = @(Get-AgentPeers)
            if ($targets.Count -eq 0) { $targets = @('*:443') }
            foreach ($target in $targets) {
                $i = $target.LastIndexOf(':')
                $targetAddress = $target.Substring(0, $i)
                $targetPort = [int]$target.Substring($i + 1)
                if ((Test-PortListHas $remotePort $targetPort) -and ($targetAddress -eq '*' -or (Test-AddressListHas $remoteAddress $targetAddress))) {
                    Stop-With 'would_cut_agent' 'That change would stop the EasyRMM agents from reaching the server. Windows applies a Block rule before any allow rule. Nothing was changed. Name another program, or limit the rule to other addresses or ports.'
                }
            }
        }
    }

    Set-NetFirewallRule -InputObject $found[0] @splat
    $data = [ordered]@{ summary = 'Firewall rule updated.'; name = $newName }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
