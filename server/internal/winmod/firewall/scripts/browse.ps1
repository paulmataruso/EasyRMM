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

# A path the browse and program-file reads may open: an absolute path on a local fixed disk. No share, no device path, no "..".
function Assert-LocalPath($fn_path) {
    if ($fn_path -notmatch '^[A-Za-z]:\\') { Stop-With 'path_refused' 'Only a folder on a local disk can be opened.' }
    if ($fn_path -match '(^|\\)\.\.?(\\|$)') { Stop-With 'path_refused' 'Only a folder on a local disk can be opened.' }
    $fn_drive = New-Object System.IO.DriveInfo($fn_path.Substring(0, 1))
    if ($fn_drive.DriveType -ne [System.IO.DriveType]::Fixed) { Stop-With 'path_refused' 'Only a folder on a local disk can be opened.' }
    if (-not (Test-Path -LiteralPath $fn_path -PathType Container)) { Stop-With 'not_found' 'That folder does not exist.' }
}

try {
    $entries = @()
    $path = ''
    $parent = ''
    if ($null -ne $p.PSObject.Properties['path']) { $path = [string]$p.path }
    if ($path -eq '') {
        # No folder named: the local disks.
        foreach ($drive in @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq [System.IO.DriveType]::Fixed -and $_.IsReady })) {
            $entries += [ordered]@{ name = [string]$drive.Name; path = [string]$drive.Name; kind = 'folder'; size = 0 }
        }
    } else {
        if ($path.Length -gt 3) { $path = $path.TrimEnd('\') }
        Assert-LocalPath $path
        $up = Split-Path -Parent $path
        if ($null -ne $up) { $parent = [string]$up }
        $dirs = @()
        $exes = @()
        foreach ($item in @(Get-ChildItem -LiteralPath $path -Force -ErrorAction SilentlyContinue | Sort-Object { [string]$_.Name })) {
            if ($item.PSIsContainer) {
                $dirs += [ordered]@{ name = [string]$item.Name; path = [string]$item.FullName; kind = 'folder'; size = 0 }
            } elseif ($item.Extension -ieq '.exe') {
                $exes += [ordered]@{ name = [string]$item.Name; path = [string]$item.FullName; kind = 'file'; size = [int64]$item.Length }
            }
        }
        $entries = @($dirs) + @($exes)
    }
    $more = $false
    if ($entries.Count -gt 500) { $entries = @($entries[0..499]); $more = $true }
    $data = $null
    while ($true) {
        $data = [ordered]@{ path = $path; parent = $parent; truncated = $more; entries = $entries }
        $json = ConvertTo-Json -InputObject $data -Compress -Depth 4
        if ($json.Length -le 48000 -or $entries.Count -le 1) { break }
        $keep = [int][Math]::Floor($entries.Count * 0.9)
        if ($keep -lt 1) { $keep = 1 }
        $entries = @($entries[0..($keep - 1)])
        $more = $true
    }
    Write-Result $true $data $null $null
} catch {
    Stop-With 'command_failed' ('The action failed: ' + $_.Exception.Message)
}
