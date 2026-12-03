Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-Prop($o, $name) {
    if ($null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}

try {
    if (-not (Get-Module -ListAvailable -Name DnsServer)) {
        Write-Result $false $null 'module_missing' 'The DnsServer PowerShell module is not installed on this computer.'
        exit 0
    }
    Import-Module DnsServer
    $enabled = [bool](Get-Prop $p 'enabled')
    if (-not $enabled) {
        Set-DnsServerScavenging -ScavengingState $false -ScavengingInterval ([timespan]::Zero)
        Write-Result $true ([ordered]@{ count = 1 }) $null $null
        exit 0
    }
    $every = [int](Get-Prop $p 'intervalHours')
    $refresh = [int](Get-Prop $p 'refreshHours')
    $norefresh = [int](Get-Prop $p 'noRefreshHours')
    Set-DnsServerScavenging -ScavengingState $true -ScavengingInterval ([timespan]::FromHours($every)) `
        -RefreshInterval ([timespan]::FromHours($refresh)) -NoRefreshInterval ([timespan]::FromHours($norefresh))
    Write-Result $true ([ordered]@{ count = 1 }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing DNS scavenging failed: ' + $_.Exception.GetType().Name)
}
