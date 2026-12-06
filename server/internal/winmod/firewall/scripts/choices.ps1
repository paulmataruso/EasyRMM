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
    # The ports the computer really uses for Remote Desktop and for OpenSSH Server, for the library's entries. A
    # port is listed only when the computer says so: nothing is guessed.
    $rdp = @()
    try {
        $pn = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name PortNumber -ErrorAction Stop).PortNumber
        if ($pn -ge 1 -and $pn -le 65535) { $rdp += [string][int]$pn }
    } catch { $rdp = @() }
    $ssh = @()
    try {
        if (@(Get-Service -Name sshd -ErrorAction SilentlyContinue).Count -gt 0) {
            $conf = Join-Path -Path ([Environment]::GetFolderPath('CommonApplicationData')) -ChildPath 'ssh\sshd_config'
            if (Test-Path -LiteralPath $conf -PathType Leaf) {
                foreach ($line in @(Get-Content -LiteralPath $conf -TotalCount 2000 -ErrorAction Stop)) {
                    if ($line -match '^\s*Port\s+(\d{1,5})\s*$') {
                        $n = [int]$Matches[1]
                        if ($n -ge 1 -and $n -le 65535 -and ($ssh -notcontains [string]$n)) { $ssh += [string]$n }
                    }
                }
            }
            # sshd with no Port line listens on its usual port: that is what it does, not a guess.
            if ($ssh.Count -eq 0) { $ssh = @('22') }
        }
    } catch { $ssh = @() }
    $total = $services.Count
    $data = $null
    while ($true) {
        $data = [ordered]@{ services = $services; adapters = $adapters; rdpPorts = @($rdp); sshPorts = @($ssh); truncated = ($services.Count -lt $total) }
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
