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

# The EasyRMM agent, the EasyPatch agent and MeshAgent: the programs that must reach the server. Found by the
# services that run them, then by the processes that run now.
function Get-AgentPrograms {
    $fn_out = @()
    $fn_wanted = @('easyrmm-agent.exe', 'meshagent.exe', 'EasyPatch.Agent.exe')
    foreach ($fn_svc in @(Get-CimInstance -ClassName Win32_Service)) {
        $fn_path = [string]$fn_svc.PathName
        if ($fn_path -match '^\s*"?([^"]+?\.exe)') {
            $fn_exe = $Matches[1]
            $fn_leaf = [System.IO.Path]::GetFileName($fn_exe)
            foreach ($fn_want in $fn_wanted) {
                if ($fn_leaf -ieq $fn_want -and ($fn_out -inotcontains $fn_exe)) { $fn_out += $fn_exe }
            }
        }
    }
    foreach ($fn_proc in @(Get-Process -Name 'easyrmm-agent', 'meshagent', 'EasyPatch.Agent' -ErrorAction SilentlyContinue)) {
        $fn_exe = [string]$fn_proc.Path
        if ($fn_exe -and ($fn_out -inotcontains $fn_exe)) { $fn_out += $fn_exe }
    }
    return $fn_out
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

function Test-Reach($fn_peer) {
    $fn_i = $fn_peer.LastIndexOf(':')
    $fn_client = New-Object System.Net.Sockets.TcpClient
    try {
        $fn_task = $fn_client.ConnectAsync($fn_peer.Substring(0, $fn_i), [int]$fn_peer.Substring($fn_i + 1))
        return ($fn_task.Wait(5000) -and $fn_client.Connected)
    } catch {
        return $false
    } finally {
        $fn_client.Dispose()
    }
}

function Set-GuardRule($fn_name, $fn_display, $fn_splat) {
    if (@(Get-NetFirewallRule -Name $fn_name -ErrorAction SilentlyContinue).Count -gt 0) { Remove-NetFirewallRule -Name $fn_name }
    New-NetFirewallRule -Name $fn_name -DisplayName $fn_display -Group 'EasyRMM-AgentGuard' -Direction Outbound -Action Allow -Enabled True -Profile Any -Description 'Added by EasyRMM so the agents keep their connection while outbound traffic is blocked. EasyRMM keeps this rule while a profile blocks outbound traffic.' @fn_splat | Out-Null
}

try {
    $name = [string]$p.profile
    $splat = @{}
    if ($null -ne $p.PSObject.Properties['enabled']) { $splat['Enabled'] = $(if ([bool]$p.enabled) { 'True' } else { 'False' }) }
    if ($null -ne $p.PSObject.Properties['defaultInboundAction']) { $splat['DefaultInboundAction'] = [string]$p.defaultInboundAction }
    if ($null -ne $p.PSObject.Properties['defaultOutboundAction']) { $splat['DefaultOutboundAction'] = [string]$p.defaultOutboundAction }
    if ($null -ne $p.PSObject.Properties['logAllowed']) { $splat['LogAllowed'] = $(if ([bool]$p.logAllowed) { 'True' } else { 'False' }) }
    if ($null -ne $p.PSObject.Properties['logBlocked']) { $splat['LogBlocked'] = $(if ([bool]$p.logBlocked) { 'True' } else { 'False' }) }
    if ($splat.Count -eq 0) { Stop-With 'nothing_to_change' 'The request changes nothing.' }

    $blocking = $splat.ContainsKey('DefaultOutboundAction') -and $splat['DefaultOutboundAction'] -eq 'Block'
    $before = [string](Get-NetFirewallProfile -Name $name).DefaultOutboundAction
    $peers = @()
    if ($blocking) {
        # Blocking outbound traffic stops the agents too, and they are the only way to undo it. Allow them first: the
        # programs, name lookups and DHCP. Windows applies a Block rule before an Allow rule, so a Block rule that
        # names an agent program is refused here as well.
        $programs = @(Get-AgentPrograms)
        if (@($programs | Where-Object { [System.IO.Path]::GetFileName([string]$_) -ieq 'easyrmm-agent.exe' }).Count -eq 0) {
            Stop-With 'agent_not_found' 'The EasyRMM agent program was not found on this computer, so outbound traffic was not blocked. Nothing was changed.'
        }
        foreach ($rule in @(Get-NetFirewallRule -Direction Outbound -Action Block -Enabled True -ErrorAction SilentlyContinue)) {
            $app = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule
            if ($programs -icontains [string]$app.Program) {
                Stop-With 'would_cut_agent' ('The rule "' + $rule.DisplayName + '" blocks an EasyRMM agent program. Windows applies it before any allow rule, so outbound traffic was not blocked. Nothing was changed.')
            }
        }
        $peers = @(Get-AgentPeers)
        foreach ($program in $programs) {
            Set-GuardRule ('EasyRMM-AgentGuard-' + [System.IO.Path]::GetFileName([string]$program)) ('EasyRMM agent guard: ' + [System.IO.Path]::GetFileName([string]$program)) @{ Program = [string]$program }
        }
        Set-GuardRule 'EasyRMM-AgentGuard-DNS-UDP' 'EasyRMM agent guard: DNS (UDP)' @{ Protocol = 'UDP'; RemotePort = '53' }
        Set-GuardRule 'EasyRMM-AgentGuard-DNS-TCP' 'EasyRMM agent guard: DNS (TCP)' @{ Protocol = 'TCP'; RemotePort = '53' }
        Set-GuardRule 'EasyRMM-AgentGuard-DHCP' 'EasyRMM agent guard: DHCP' @{ Protocol = 'UDP'; LocalPort = '68'; RemotePort = '67' }
        $have = @(Get-NetFirewallRule -Group 'EasyRMM-AgentGuard' -ErrorAction SilentlyContinue | Where-Object { [string]$_.Enabled -eq 'True' })
        if ($have.Count -lt ($programs.Count + 3)) {
            Stop-With 'command_failed' 'The rules that keep the agents connected could not be made, so outbound traffic was not blocked. Nothing was changed.'
        }
    }

    Set-NetFirewallProfile -Name $name @splat

    if ($blocking -and $peers.Count -gt 0) {
        # The agent's own connection must still open. If it does not, put the old setting back.
        $reached = $false
        foreach ($peer in ($peers | Select-Object -First 3)) {
            if (Test-Reach $peer) { $reached = $true }
        }
        if (-not $reached) {
            Set-NetFirewallProfile -Name $name -DefaultOutboundAction $before
            Stop-With 'agent_unreachable' 'After outbound traffic was blocked, the agent could not open a connection to its server, so the profile was put back as it was.'
        }
    }
    $data = [ordered]@{ summary = 'Firewall profile updated.'; name = $name }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
