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
    Add-RuleFields $splat $p

    New-NetFirewallRule @splat | Out-Null
    $made = @(Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue)
    $ruleId = ''
    if ($made.Count -eq 1) { $ruleId = [string]$made[0].Name }
    $data = [ordered]@{ summary = 'Firewall rule created.'; name = $name; ruleId = $ruleId }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
