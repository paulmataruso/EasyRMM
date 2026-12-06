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
    $profiles = @()
    foreach ($pr in @(Get-NetFirewallProfile -PolicyStore ActiveStore)) {
        $profiles += [ordered]@{
            name                  = [string]$pr.Name
            enabled               = ([string]$pr.Enabled -eq 'True')
            defaultInboundAction  = [string]$pr.DefaultInboundAction
            defaultOutboundAction = [string]$pr.DefaultOutboundAction
            logAllowed            = ([string]$pr.LogAllowed -eq 'True')
            logBlocked            = ([string]$pr.LogBlocked -eq 'True')
            logFileName           = [string]$pr.LogFileName
            logMaxSizeKb          = [int]$pr.LogMaxSizeKilobytes
            localRulesIgnored     = ([string]$pr.AllowLocalFirewallRules -eq 'False')
        }
    }
    $all = @(Get-NetFirewallRule -PolicyStore ActiveStore)
    $enabled = @($all | Where-Object { [string]$_.Enabled -eq 'True' })
    $inbound = @($all | Where-Object { [string]$_.Direction -eq 'Inbound' })
    $outbound = @($all | Where-Object { [string]$_.Direction -eq 'Outbound' })
    $data = [ordered]@{
        profiles = $profiles
        rules    = [ordered]@{
            total    = $all.Count
            enabled  = $enabled.Count
            inbound  = $inbound.Count
            outbound = $outbound.Count
            local    = @($all | Where-Object { [string]$_.PolicyStoreSourceType -eq 'Local' }).Count
            policy   = @($all | Where-Object { [string]$_.PolicyStoreSourceType -eq 'GroupPolicy' }).Count
        }
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
