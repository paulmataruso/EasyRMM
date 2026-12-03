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
    $list = [string](Get-Prop $p 'forwarders')
    $addresses = @($list.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' } | ForEach-Object { [System.Net.IPAddress]::Parse($_) })
    $root = [bool](Get-Prop $p 'useRootHint')
    if ($addresses.Count -eq 0) {
        # No forwarders: the server resolves from the root hints, whatever the flag says.
        $current = @((Get-DnsServerForwarder).IPAddress)
        if ($current.Count -gt 0) { Remove-DnsServerForwarder -IPAddress $current -Force }
        Write-Result $true ([ordered]@{ count = 0 }) $null $null
        exit 0
    }
    Set-DnsServerForwarder -IPAddress $addresses -UseRootHint $root
    Write-Result $true ([ordered]@{ count = $addresses.Count }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing the DNS forwarders failed: ' + $_.Exception.GetType().Name)
}
