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
    $services = @()
    foreach ($s in @(Get-CimInstance -ClassName Win32_Service | Sort-Object { [string]$_.DisplayName })) {
        $path = [string]$s.PathName
        if ($path.Length -gt 200) { $path = $path.Substring(0, 200) }
        $services += [ordered]@{ name = [string]$s.Name; displayName = [string]$s.DisplayName; path = $path }
    }
    $adapters = @()
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue | Sort-Object { [string]$_.Name })) {
        $adapters += [ordered]@{ name = [string]$a.Name; description = [string]$a.InterfaceDescription; status = [string]$a.Status }
    }
    $total = $services.Count
    $data = $null
    while ($true) {
        $data = [ordered]@{ services = $services; adapters = $adapters; truncated = ($services.Count -lt $total) }
        $json = ConvertTo-Json -InputObject $data -Compress -Depth 4
        if ($json.Length -le 48000 -or $services.Count -le 1) { break }
        $keep = [int][Math]::Floor($services.Count * 0.9)
        if ($keep -lt 1) { $keep = 1 }
        $services = @($services[0..($keep - 1)])
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
