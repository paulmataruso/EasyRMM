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
    $steps = @()

    $rules = Get-NetFirewallRule -DisplayName 'EasyRMM WinRM*' -ErrorAction SilentlyContinue
    foreach ($rule in @($rules)) {
        Remove-NetFirewallRule -InputObject $rule
        $steps += "Removed firewall rule '$($rule.DisplayName)'."
    }

    try {
        $listeners = & winrm enumerate winrm/config/listener 2>&1 | Out-String
        $addresses = @()
        foreach ($line in ($listeners -split "`n")) {
            if ($line -match 'ListeningOn\s*=\s*(.+)') { }
            if ($line -match 'Address\s*=\s*(\S+)') { $addresses += $Matches[1].Trim() }
        }
        foreach ($line in ($listeners -split "`n")) {
            if ($line -match 'Transport\s*=\s*(\S+)') {
                $t = $Matches[1].Trim()
                try {
                    & winrm delete "winrm/config/listener?Address=*+Transport=$t" 2>&1 | Out-Null
                    $steps += "Deleted $t listener."
                } catch {
                    $steps += "Could not delete $t listener: $($_.Exception.Message)"
                }
            }
        }
    } catch {}

    $svc = Get-Service -Name WinRM -ErrorAction SilentlyContinue
    if ($null -ne $svc -and $svc.Status -eq 'Running') {
        Stop-Service -Name WinRM -Force
        Set-Service -Name WinRM -StartupType Manual
        $steps += 'Stopped WinRM service and set to Manual.'
    }

    $data = [ordered]@{
        summary = ($steps -join ' ')
        steps   = $steps
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
