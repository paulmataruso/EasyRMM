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

    Set-NetFirewallRule -InputObject $found[0] @splat
    $data = [ordered]@{ summary = 'Firewall rule updated.'; name = $newName }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
