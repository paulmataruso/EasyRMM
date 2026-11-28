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
    $svc = Get-Service -Name WinRM -ErrorAction SilentlyContinue
    $svcState = if ($null -ne $svc) { [string]$svc.Status } else { 'NotInstalled' }
    $svcStart = if ($null -ne $svc) { [string]$svc.StartType } else { '' }

    $listeners = @()
    $auth = [ordered]@{}
    $config = [ordered]@{}

    if ($svcState -eq 'Running') {
        try {
            $raw = & winrm enumerate winrm/config/listener 2>&1 | Out-String
            $current = $null
            foreach ($line in ($raw -split "`n")) {
                $s = $line.Trim()
                if ($s -match '^Listener\s*$' -or $s -match '^Listener\s+\[') {
                    if ($null -ne $current) { $listeners += $current }
                    $current = [ordered]@{ address = ''; transport = ''; port = 0; hostname = ''; enabled = $false; certThumbprint = '' }
                }
                if ($null -ne $current) {
                    if ($s -match '^\s*Address\s*=\s*(.+)') { $current.address = $Matches[1].Trim() }
                    if ($s -match '^\s*Transport\s*=\s*(.+)') { $current.transport = $Matches[1].Trim() }
                    if ($s -match '^\s*Port\s*=\s*(\d+)') { $current.port = [int]$Matches[1] }
                    if ($s -match '^\s*Hostname\s*=?\s*(.*)') { $current.hostname = $Matches[1].Trim() }
                    if ($s -match '^\s*Enabled\s*=\s*(.+)') { $current.enabled = $Matches[1].Trim() -eq 'true' }
                    if ($s -match '^\s*CertificateThumbprint\s*=\s*(.+)') { $current.certThumbprint = $Matches[1].Trim() }
                }
            }
            if ($null -ne $current) { $listeners += $current }
        } catch {}

        try {
            $a = & winrm get winrm/config/service/auth 2>&1 | Out-String
            foreach ($line in ($a -split "`n")) {
                $s = $line.Trim()
                if ($s -match '^\s*(Basic|Kerberos|Negotiate|Certificate|CredSSP)\s*=\s*(true|false)') {
                    $auth[$Matches[1]] = ($Matches[2] -eq 'true')
                }
            }
        } catch {}

        try {
            $c = & winrm get winrm/config/service 2>&1 | Out-String
            foreach ($line in ($c -split "`n")) {
                $s = $line.Trim()
                if ($s -match '^\s*AllowUnencrypted\s*=\s*(true|false)') { $config['allowUnencrypted'] = ($Matches[1] -eq 'true') }
                if ($s -match '^\s*MaxConcurrentOperationsPerUser\s*=\s*(\d+)') { $config['maxConcurrentOpsPerUser'] = [int]$Matches[1] }
                if ($s -match '^\s*MaxConnections\s*=\s*(\d+)') { $config['maxConnections'] = [int]$Matches[1] }
            }
        } catch {}
    }

    $fw = @()
    try {
        $rules = Get-NetFirewallRule -DisplayName '*WinRM*' -ErrorAction SilentlyContinue
        if ($null -eq $rules) { $rules = Get-NetFirewallRule -DisplayName '*Windows Remote Management*' -ErrorAction SilentlyContinue }
        foreach ($rule in @($rules)) {
            $portFilter = $rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
            $fw += [ordered]@{
                name      = [string]$rule.DisplayName
                enabled   = $rule.Enabled -eq 'True'
                direction = [string]$rule.Direction
                action    = [string]$rule.Action
                port      = if ($null -ne $portFilter) { [string]$portFilter.LocalPort } else { '' }
                profile   = [string]$rule.Profile
            }
        }
    } catch {}

    $data = [ordered]@{
        service   = [ordered]@{
            state     = $svcState
            startType = $svcStart
        }
        listeners = $listeners
        auth      = $auth
        config    = $config
        firewall  = $fw
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.GetType().Name)
}
