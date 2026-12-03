<#
.SYNOPSIS
Lists the largest files under a folder: size, when each was last written, and where it is.

.DESCRIPTION
EasyRMM built-in script win.disk.largest-files. Read-only.
Junctions and symbolic links are not followed, files that are only in the cloud (OneDrive) are left out, and folders
that cannot be read are counted and named.
Exit code 0: the folder was searched. Exit code 1: the folder does not exist or cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Path = 'C:\Users',

    [ValidateRange(1, 200)]
    [int]$Top = 25,

    [ValidateRange(1, 1048576)]
    [int]$MinimumMB = 100
)

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# The search stops by itself well before the run's time is up, so that what was found is still reported.
$budgetSeconds = 1500
$clock = [System.Diagnostics.Stopwatch]::StartNew()

# File attributes as Windows numbers them.
$folderBit = 0x10
$reparseBit = 0x400
# Offline, recall on open, recall on data access: the content is not on this disk (a OneDrive file that is only online).
$notOnDiskBits = 0x1000 -bor 0x40000 -bor 0x400000
# Recall on open, recall on data access: listing the folder would fetch it from the cloud.
$cloudOnlyFolderBits = 0x40000 -bor 0x400000

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [math]::Ceiling($Bytes / 1KB)
}

# Windows reads a path longer than 260 characters only in its long form, \\?\C:\... (\\?\UNC\server\share\...).
function ConvertTo-LongPath {
    param([string]$Folder)
    if ($Folder.StartsWith('\\?\')) { return $Folder }
    if ($Folder.StartsWith('\\')) { return '\\?\UNC\' + $Folder.Substring(2) }
    return '\\?\' + $Folder
}

function ConvertFrom-LongPath {
    param([string]$Folder)
    if ($Folder.StartsWith('\\?\UNC\')) { return '\\' + $Folder.Substring(8) }
    if ($Folder.StartsWith('\\?\')) { return $Folder.Substring(4) }
    return $Folder
}

# The folders that OneDrive, or another provider of files on demand, keeps in step with the cloud, as each
# provider registers them with Windows. In them every folder is a reparse point without being a link.
function Get-CloudFolder {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager'
    foreach ($provider in @(Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue)) {
        $users = Get-Item -LiteralPath (Join-Path $provider.PSPath 'UserSyncRoots') -ErrorAction SilentlyContinue
        if ($null -eq $users) { continue }
        foreach ($name in $users.GetValueNames()) {
            $folder = [string]$users.GetValue($name)
            if ($folder -match '^[A-Za-z]:\\') { $folder.TrimEnd('\') + '\' }
        }
    }
}
$cloudFolders = @(Get-CloudFolder)

# Whether a folder that is a reparse point is walked. A junction, a symbolic link or a mounted volume leads
# somewhere else and never is; only a folder inside a cloud provider's folder is a reparse point without being one.
function Test-Walkable {
    param([string]$Folder)
    $plain = (ConvertFrom-LongPath $Folder) + '\'
    $inCloudFolder = $false
    foreach ($cloudFolder in $cloudFolders) {
        if ($plain.StartsWith($cloudFolder, [System.StringComparison]::OrdinalIgnoreCase)) { $inCloudFolder = $true }
    }
    if (-not $inCloudFolder) { return $false }
    try {
        $type = (Get-Item -LiteralPath $Folder -Force -ErrorAction Stop).LinkType
        return (-not $type)
    } catch {
        return $false
    }
}

if ($Path -match '^[A-Za-z]:$') { $Path += '\' }
if ($Path -notmatch '^([A-Za-z]:\\|\\\\)') {
    Write-Output ('Result: {0} is not a full path. Give the folder with its drive, as in C:\Users.' -f $Path)
    exit 1
}
$root = $Path
try { $root = [System.IO.Path]::GetFullPath($Path) } catch { $root = $Path }
if ($root.Length -gt 3) { $root = $root.TrimEnd('\') }
# The long form where this Windows takes it, the plain one otherwise.
$walkRoot = ConvertTo-LongPath $root
$exists = $false
try { $exists = [System.IO.Directory]::Exists($walkRoot) } catch { $exists = $false }
if (-not $exists) {
    $walkRoot = $root
    try { $exists = [System.IO.Directory]::Exists($walkRoot) } catch { $exists = $false }
}
if (-not $exists) {
    Write-Output ('Result: the folder {0} does not exist on this computer.' -f $root)
    exit 1
}
try {
    $null = @([System.IO.DirectoryInfo]::new($walkRoot).EnumerateFileSystemInfos() | Select-Object -First 1)
} catch {
    Write-Output ('Result: the folder {0} cannot be read: {1}' -f $root, $_.Exception.GetBaseException().Message.Replace('\\?\UNC\', '\\').Replace('\\?\', ''))
    exit 1
}

[long]$minimumBytes = [long]$MinimumMB * 1MB
# Rises when the list is cut down to the largest, so that smaller files are no longer kept.
[long]$floor = $minimumBytes
[long]$foundCount = 0
[long]$foundBytes = 0
[long]$files = 0
[long]$links = 0
[long]$cloud = 0
$outOfTime = $false
$unreadable = New-Object 'System.Collections.Generic.List[string]'
$found = New-Object 'System.Collections.Generic.List[object]'
$stack = New-Object 'System.Collections.Generic.Stack[string]'
$stack.Push($walkRoot)
while ($stack.Count -gt 0) {
    if ($clock.Elapsed.TotalSeconds -gt $budgetSeconds) {
        $outOfTime = $true
        break
    }
    $current = $stack.Pop()
    try {
        foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
            $attributes = [int]$entry.Attributes
            if ($attributes -band $folderBit) {
                if ($attributes -band $cloudOnlyFolderBits) {
                    $cloud++
                } elseif (($attributes -band $reparseBit) -and -not (Test-Walkable $entry.FullName)) {
                    $links++
                } else {
                    $stack.Push($entry.FullName)
                }
            } elseif ($attributes -band $notOnDiskBits) {
                $cloud++
            } else {
                $files++
                $length = $entry.Length
                if ($length -ge $minimumBytes) {
                    $foundCount++
                    $foundBytes += $length
                    if ($length -ge $floor) {
                        $found.Add([pscustomobject]@{ Bytes = $length; Written = $entry.LastWriteTime; File = (ConvertFrom-LongPath $entry.FullName) })
                    }
                }
            }
        }
    } catch {
        $unreadable.Add((ConvertFrom-LongPath $current))
    }
    # Only the largest are kept, so that a low minimum on a full disk does not fill the memory.
    if ($found.Count -gt 5000) {
        $kept = @($found | Sort-Object -Property Bytes -Descending | Select-Object -First $Top)
        $found.Clear()
        $found.AddRange($kept)
        $floor = $kept[-1].Bytes
    }
}

$largest = @($found | Sort-Object -Property @{ Expression = 'Bytes'; Descending = $true }, File | Select-Object -First $Top)
Write-Output ('== Largest files under {0} (of {1} MB or more) ==' -f $root, $MinimumMB)
if ($largest.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Output ('{0,12}  {1,-16}  {2}' -f 'Size', 'Last written', 'File')
    foreach ($file in $largest) {
        Write-Output ('{0,12}  {1,-16}  {2}' -f (Format-Size $file.Bytes), $file.Written.ToString('yyyy-MM-dd HH:mm'), $file.File)
    }
    if ($foundCount -gt $largest.Count) {
        Write-Output ('... and {0:N0} more of {1} MB or more.' -f ($foundCount - $largest.Count), $MinimumMB)
    }
}
Write-Output ''

Write-Output '== Summary =='
Write-Output ('Files searched: {0:N0}' -f $files)
Write-Output ('Found:          {0:N0} of {1} MB or more, {2} together' -f $foundCount, $MinimumMB, (Format-Size $foundBytes))
Write-Output ('Time taken:     {0} s' -f [math]::Round($clock.Elapsed.TotalSeconds))
if ($links -gt 0) {
    Write-Output ('Not followed:   {0:N0} (junctions, symbolic links and mounted volumes)' -f $links)
}
if ($cloud -gt 0) {
    Write-Output ('Only in cloud:  {0:N0} (files and folders that are not on this disk, so left out)' -f $cloud)
}
if ($unreadable.Count -gt 0) {
    Write-Output ('Not read:       {0:N0} (folders that could not be opened)' -f $unreadable.Count)
    $unreadable | Select-Object -First 10 | ForEach-Object { Write-Output ('  ' + $_) }
    if ($unreadable.Count -gt 10) { Write-Output ('  ... and {0:N0} more.' -f ($unreadable.Count - 10)) }
}
if ($outOfTime) {
    Write-Output ('Out of time:    the search was stopped after {0} minutes; part of the folder was not searched.' -f [math]::Round($budgetSeconds / 60))
}
Write-Output ''

$incomplete = if ($outOfTime) { ' The search ran out of time: search a folder further down.' } else { '' }
if ($foundCount -eq 0) {
    Write-Output ('Result: no file of {0} MB or more under {1}.{2}' -f $MinimumMB, $root, $incomplete)
} elseif ($foundCount -eq 1) {
    Write-Output ('Result: one file of {0} MB or more under {1}, of {2}.{3}' -f $MinimumMB, $root, (Format-Size $foundBytes), $incomplete)
} else {
    Write-Output ('Result: {0:N0} files of {1} MB or more under {2}, {3} together; the largest is {4}.{5}' -f $foundCount, $MinimumMB, $root, (Format-Size $foundBytes), (Format-Size $largest[0].Bytes), $incomplete)
}
exit 0
