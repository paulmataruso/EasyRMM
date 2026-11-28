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
    $transport = if ($p.transport) { $p.transport } else { 'HTTP' }
    $steps = @()

    $svc = Get-Service -Name WinRM -ErrorAction SilentlyContinue
    if ($null -eq $svc) { Stop-With 'not_available' 'The WinRM service is not installed on this computer.' }

    if ($svc.Status -ne 'Running') {
        Set-Service -Name WinRM -StartupType Automatic
        Start-Service -Name WinRM
        $steps += 'Started WinRM service and set to Automatic.'
    } elseif ($svc.StartType -ne 'Automatic') {
        Set-Service -Name WinRM -StartupType Automatic
        $steps += 'Set WinRM service startup to Automatic.'
    }

    $existing = @()
    try {
        $raw = & winrm enumerate winrm/config/listener 2>&1 | Out-String
        foreach ($line in ($raw -split "`n")) {
            if ($line -match 'Transport\s*=\s*(\S+)') { $existing += $Matches[1].Trim() }
        }
    } catch {}

    if ($transport -eq 'HTTPS') {
        if ($existing -notcontains 'HTTPS') {
            $cert = $null
            $fqdn = [System.Net.Dns]::GetHostEntry([Environment]::MachineName).HostName
            $certs = Get-ChildItem -Path Cert:\LocalMachine\My -SSLServerAuthentication -ErrorAction SilentlyContinue |
                Where-Object { $_.Subject -match "CN=$([regex]::Escape($fqdn))" -or $_.DnsNameList.Unicode -contains $fqdn } |
                Where-Object { $_.NotAfter -gt (Get-Date) } |
                Sort-Object NotAfter -Descending
            if ($certs.Count -gt 0) {
                $cert = $certs[0]
                $steps += "Using existing certificate $($cert.Thumbprint) for $fqdn."
            } else {
                $cert = New-SelfSignedCertificate -DnsName $fqdn -CertStoreLocation Cert:\LocalMachine\My -NotAfter (Get-Date).AddYears(3) -KeyAlgorithm RSA -KeyLength 2048
                $steps += "Created self-signed certificate $($cert.Thumbprint) for $fqdn."
            }
            & winrm create winrm/config/listener?Address=*+Transport=HTTPS "@{Hostname=`"$fqdn`";CertificateThumbprint=`"$($cert.Thumbprint)`"}" 2>&1 | Out-Null
            $steps += 'Created HTTPS listener.'
        } else {
            $steps += 'HTTPS listener already exists.'
        }
    } else {
        if ($existing -notcontains 'HTTP') {
            & winrm create winrm/config/listener?Address=*+Transport=HTTP 2>&1 | Out-Null
            $steps += 'Created HTTP listener.'
        } else {
            $steps += 'HTTP listener already exists.'
        }
    }

    & winrm set winrm/config/service/auth '@{Negotiate="true"}' 2>&1 | Out-Null

    if ($transport -eq 'HTTP') {
        & winrm set winrm/config/service/auth '@{Basic="true"}' 2>&1 | Out-Null
        $steps += 'Enabled Basic and Negotiate authentication.'
    } else {
        & winrm set winrm/config/service/auth '@{Certificate="true"}' 2>&1 | Out-Null
        $steps += 'Enabled Negotiate and Certificate authentication.'
    }

    $port = if ($transport -eq 'HTTPS') { 5986 } else { 5985 }
    $ruleName = "EasyRMM WinRM $transport"
    $rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
    if ($null -eq $rule) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow -Profile Domain,Private -Enabled True | Out-Null
        $steps += "Created firewall rule '$ruleName' for port $port (Domain,Private)."
    } else {
        if ($rule.Enabled -ne 'True') {
            Set-NetFirewallRule -DisplayName $ruleName -Enabled True
            $steps += "Enabled existing firewall rule '$ruleName'."
        } else {
            $steps += "Firewall rule '$ruleName' already exists and is enabled."
        }
    }

    & winrm set winrm/config/service '@{AllowUnencrypted="false"}' 2>&1 | Out-Null
    $steps += 'Set AllowUnencrypted to false.'

    $data = [ordered]@{
        summary   = ($steps -join ' ')
        transport = $transport
        port      = $port
        steps     = $steps
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
