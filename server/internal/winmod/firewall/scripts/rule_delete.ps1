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
    Remove-NetFirewallRule -InputObject $found[0]
    $data = [ordered]@{ summary = 'Firewall rule deleted.'; name = $name }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
