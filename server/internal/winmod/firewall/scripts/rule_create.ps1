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
    $existing = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0) { Stop-With 'already_exists' 'A firewall rule with that name already exists.' }

    $splat = @{
        DisplayName = $name
        Direction   = [string]$p.direction
        Action      = [string]$p.action
        Group       = 'EasyRMM'
        Enabled     = 'True'
    }
    if ($null -ne $p.PSObject.Properties['enabled'] -and -not [bool]$p.enabled) { $splat['Enabled'] = 'False' }
    if ($null -ne $p.PSObject.Properties['description']) { $splat['Description'] = [string]$p.description }
    if ($null -ne $p.PSObject.Properties['profile']) { $splat['Profile'] = ([string]$p.profile).Split(',') }
    if ($null -ne $p.PSObject.Properties['protocol']) { $splat['Protocol'] = [string]$p.protocol }
    if ($null -ne $p.PSObject.Properties['localPort']) { $splat['LocalPort'] = ([string]$p.localPort).Split(',') }
    if ($null -ne $p.PSObject.Properties['remotePort']) { $splat['RemotePort'] = ([string]$p.remotePort).Split(',') }
    if ($null -ne $p.PSObject.Properties['program']) { $splat['Program'] = [string]$p.program }
    if ($null -ne $p.PSObject.Properties['remoteAddress']) { $splat['RemoteAddress'] = ([string]$p.remoteAddress).Split(',') }

    New-NetFirewallRule @splat | Out-Null
    $data = [ordered]@{ summary = 'Firewall rule created.'; name = $name }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
