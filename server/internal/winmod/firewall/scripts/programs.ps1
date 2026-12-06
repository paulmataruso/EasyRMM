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

function Get-RegText($fn_props, $fn_name) {
    $fn_item = $fn_props.PSObject.Properties[$fn_name]
    if ($null -eq $fn_item -or $null -eq $fn_item.Value) { return '' }
    return ([string]$fn_item.Value).Trim()
}

try {
    $limit = 200
    $offset = 0
    if ($null -ne $p.PSObject.Properties['limit']) { $limit = [int]$p.limit }
    if ($null -ne $p.PSObject.Properties['offset']) { $offset = [int]$p.offset }

    # The installed software: the programs the Uninstall keys list, with the folder they were installed to and, where the
    # icon names one, the program itself.
    $roots = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')
    $found = @{}
    foreach ($root in $roots) {
        foreach ($key in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue
            if ($null -eq $props) { continue }
            $name = Get-RegText $props 'DisplayName'
            if ($name -eq '') { continue }
            if ((Get-RegText $props 'SystemComponent') -eq '1') { continue }
            if ((Get-RegText $props 'ParentKeyName') -ne '') { continue }
            $location = (Get-RegText $props 'InstallLocation').Trim('"').TrimEnd('\')
            if ($location -notmatch '^[A-Za-z]:\\') { $location = '' }
            $exe = ''
            $icon = (Get-RegText $props 'DisplayIcon')
            if ($icon -match '^\s*"?([A-Za-z]:\\[^",]+?\.exe)') {
                $candidate = $Matches[1]
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { $exe = $candidate }
            }
            $dedup = $name.ToLowerInvariant() + '|' + $location.ToLowerInvariant()
            if ($found.ContainsKey($dedup)) { continue }
            $found[$dedup] = [ordered]@{
                name            = $name
                publisher       = (Get-RegText $props 'Publisher')
                version         = (Get-RegText $props 'DisplayVersion')
                installLocation = $location
                executable      = $exe
            }
        }
    }
    $all = @($found.Values | Sort-Object { [string]$_.name })
    $total = $all.Count
    if ($offset -gt $total) { $offset = $total }
    if ($offset -lt 0) { $offset = 0 }
    if ($limit -lt 0) { $limit = 0 }
    $rows = @($all | Select-Object -Skip $offset -First $limit)
    $data = $null
    while ($true) {
        $data = [ordered]@{ total = $total; returned = $rows.Count; truncated = (($total - $offset) -gt $rows.Count); offset = $offset; programs = $rows }
        $json = ConvertTo-Json -InputObject $data -Compress -Depth 4
        if ($json.Length -le 48000 -or $rows.Count -le 1) { break }
        $keep = [int][Math]::Floor($rows.Count * 0.9)
        if ($keep -lt 1) { $keep = 1 }
        $rows = @($rows[0..($keep - 1)])
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
