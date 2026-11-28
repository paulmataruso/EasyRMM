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
    $name = [string]$p.profile
    $splat = @{}
    if ($null -ne $p.PSObject.Properties['enabled']) { $splat['Enabled'] = $(if ([bool]$p.enabled) { 'True' } else { 'False' }) }
    if ($null -ne $p.PSObject.Properties['defaultInboundAction']) { $splat['DefaultInboundAction'] = [string]$p.defaultInboundAction }
    if ($null -ne $p.PSObject.Properties['defaultOutboundAction']) { $splat['DefaultOutboundAction'] = [string]$p.defaultOutboundAction }
    if ($null -ne $p.PSObject.Properties['logAllowed']) { $splat['LogAllowed'] = $(if ([bool]$p.logAllowed) { 'True' } else { 'False' }) }
    if ($null -ne $p.PSObject.Properties['logBlocked']) { $splat['LogBlocked'] = $(if ([bool]$p.logBlocked) { 'True' } else { 'False' }) }
    if ($splat.Count -eq 0) { Stop-With 'nothing_to_change' 'The request changes nothing.' }

    Set-NetFirewallProfile -Name $name @splat
    $data = [ordered]@{ summary = 'Firewall profile updated.'; name = $name }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
