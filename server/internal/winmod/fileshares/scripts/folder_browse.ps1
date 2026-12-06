Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
# The folder picker of the share form (ADR-0076): the fixed disks, or one folder's sub-folders. It lists folders and nothing
# else, never one under Windows, Program Files, System Volume Information, SYSVOL or an EasyRMM or EasyPatch folder, never a
# link (reparse point), and nothing that is hidden or a system folder. It changes nothing.
function Get-BrowseRefusal([string]$Full) {
    $segments = @($Full.Substring(3).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries))
    for ($i = 0; $i -lt $segments.Count; $i++) {
        $seg = [string]$segments[$i]
        if ($seg -match '~[0-9]') { return 'A short (8.3) name is not allowed in the path.' }
        if ($seg -ieq 'SYSVOL' -or $seg -like 'EasyRMM*' -or $seg -like 'EasyPatch*') { return 'This folder is protected and is not listed.' }
        if ($i -eq 0 -and @('Windows', 'Program Files', 'Program Files (x86)', 'System Volume Information', '$Recycle.Bin') -contains $seg) {
            return 'This folder belongs to Windows or to a program and is not listed.'
        }
    }
    foreach ($fixed in @([Environment]::GetFolderPath('Windows'), [Environment]::GetFolderPath('ProgramFiles'), [Environment]::GetFolderPath('ProgramFilesX86'))) {
        if ($fixed -and (Test-PathUnder $Full $fixed)) { return 'This folder belongs to Windows or to a program and is not listed.' }
    }
    return ''
}
try {
    $volumes = @()
    foreach ($di in [System.IO.DriveInfo]::GetDrives()) {
        if ($di.DriveType.ToString() -ne 'Fixed' -or -not $di.IsReady) { continue }
        $volumes += [ordered]@{ path = [string]$di.Name; label = [string]$di.VolumeLabel; freeBytes = [long]$di.AvailableFreeSpace; sizeBytes = [long]$di.TotalSize }
    }
    $items = @()
    $truncated = $false
    $shown = ''
    $parent = ''
    $target = [string](Get-Prop $p 'path')
    if ($target -ne '') {
        if ($target -notmatch '^[A-Za-z]:\\') { Stop-Result 'path_refused' 'The path must start with a drive letter, as C:\.' }
        $full = [System.IO.Path]::GetFullPath($target).TrimEnd('\')
        $full = $full.PadRight(3, '\')
        $fixedDisk = $false
        foreach ($v in $volumes) { if ($v.path.Substring(0, 1) -ieq $full.Substring(0, 1)) { $fixedDisk = $true } }
        if (-not $fixedDisk) { Stop-Result 'path_refused' 'Only a fixed disk of this computer can be browsed.' }
        $why = Get-BrowseRefusal $full
        if ($why -ne '') { Stop-Result 'protected_path' $why }
        $walk = $full.Substring(0, 3)
        foreach ($seg in @($full.Substring(3).Split([char[]]@('\'), [StringSplitOptions]::RemoveEmptyEntries))) {
            $walk = Join-Path $walk $seg
            $step = Get-Item -LiteralPath $walk -Force -ErrorAction SilentlyContinue
            if ($null -eq $step) { break }
            if (([int]$step.Attributes -band [int][System.IO.FileAttributes]::ReparsePoint) -ne 0) { Stop-Result 'path_refused' 'The path goes through a link (a reparse point), which is not allowed.' }
        }
        if (-not (Test-Path -LiteralPath $full -PathType Container)) { Stop-Result 'path_not_found' 'That folder does not exist on this computer.' }
        $shown = $full.TrimEnd('\').PadRight(3, '\')
        $up = [System.IO.Path]::GetDirectoryName($shown)
        if ($null -ne $up) { $parent = $up }
        $folders = @()
        foreach ($d in @((New-Object System.IO.DirectoryInfo $full).EnumerateDirectories())) {
            $hide = [int]$d.Attributes -band ([int][System.IO.FileAttributes]::ReparsePoint -bor [int][System.IO.FileAttributes]::Hidden -bor [int][System.IO.FileAttributes]::System)
            if ($hide -ne 0) { continue }
            if ((Get-BrowseRefusal ([string]$d.FullName)) -ne '') { continue }
            $folders += [ordered]@{ name = [string]$d.Name; path = [string]$d.FullName; kind = 'folder' }
        }
        $folders = @($folders | Sort-Object -Property @{ Expression = { $_.name.ToLowerInvariant() } })
        if ($folders.Count -gt 500) { $truncated = $true; $folders = @($folders[0..499]) }
        $items = @($folders)
    }
    Write-Result $true ([ordered]@{ path = $shown; parent = $parent; volumes = @($volumes); defaults = @(); items = @($items); truncated = $truncated }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the folders failed: ' + $_.Exception.GetType().Name)
}
