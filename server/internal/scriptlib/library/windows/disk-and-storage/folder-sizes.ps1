<#
.SYNOPSIS
Shows the size of each folder directly inside a folder, largest first, to find what fills a disk.

.DESCRIPTION
EasyRMM built-in script win.disk.folder-sizes. Read-only.
A size is the sum of the lengths of the files, as File Explorer shows it. Junctions, symbolic links and mounted
volumes are not followed, files that are only in the cloud (OneDrive) are not counted, and what cannot be read is
counted and named.
Exit code 0: the folder was measured. Exit code 1: the folder does not exist or cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Path = 'C:\',

    [ValidateRange(1, 200)]
    [int]$Top = 25
)

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# The walk stops by itself well before the run's time is up, so that what was measured is still reported.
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

# Adds up a folder and everything below it.
function Measure-Tree {
    param([string]$Folder)
    [long]$bytes = 0
    [long]$files = 0
    [long]$folders = 0
    [long]$links = 0
    [long]$cloud = 0
    $partial = $false
    $unreadable = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        if ($clock.Elapsed.TotalSeconds -gt $budgetSeconds) {
            $partial = $true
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
                        $folders++
                        $stack.Push($entry.FullName)
                    }
                } elseif ($attributes -band $notOnDiskBits) {
                    $cloud++
                } else {
                    $files++
                    $bytes += $entry.Length
                }
            }
        } catch {
            $unreadable.Add((ConvertFrom-LongPath $current))
        }
    }
    [pscustomobject]@{
        Bytes      = $bytes
        Files      = $files
        Folders    = $folders
        Links      = $links
        Cloud      = $cloud
        Unreadable = $unreadable
        Partial    = $partial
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

# The folder's own entries: its files are one row, each folder in it another.
[long]$ownBytes = 0
[long]$ownFiles = 0
[long]$totalLinks = 0
[long]$totalCloud = 0
$children = New-Object 'System.Collections.Generic.List[object]'
try {
    foreach ($entry in [System.IO.DirectoryInfo]::new($walkRoot).EnumerateFileSystemInfos()) {
        $attributes = [int]$entry.Attributes
        if ($attributes -band $folderBit) {
            if ($attributes -band $cloudOnlyFolderBits) {
                $totalCloud++
            } elseif (($attributes -band $reparseBit) -and -not (Test-Walkable $entry.FullName)) {
                $totalLinks++
            } else {
                $children.Add($entry)
            }
        } elseif ($attributes -band $notOnDiskBits) {
            $totalCloud++
        } else {
            $ownFiles++
            $ownBytes += $entry.Length
        }
    }
} catch {
    Write-Output ('Result: the folder {0} cannot be read: {1}' -f $root, $_.Exception.GetBaseException().Message.Replace('\\?\UNC\', '\\').Replace('\\?\', ''))
    exit 1
}

$rows = New-Object 'System.Collections.Generic.List[object]'
$rows.Add([pscustomobject]@{ Name = '(files directly in this folder)'; Bytes = $ownBytes; Files = $ownFiles; Folders = 0; NotRead = 0; Partial = $false })
[long]$totalBytes = $ownBytes
[long]$totalFiles = $ownFiles
[long]$totalFolders = 0
$notRead = New-Object 'System.Collections.Generic.List[string]'
$notMeasured = 0
foreach ($child in $children) {
    if ($clock.Elapsed.TotalSeconds -gt $budgetSeconds) {
        $notMeasured++
        continue
    }
    $sum = Measure-Tree $child.FullName
    $rows.Add([pscustomobject]@{ Name = $child.Name; Bytes = $sum.Bytes; Files = $sum.Files; Folders = $sum.Folders; NotRead = $sum.Unreadable.Count; Partial = $sum.Partial })
    $totalBytes += $sum.Bytes
    $totalFiles += $sum.Files
    $totalFolders += 1 + $sum.Folders
    $totalLinks += $sum.Links
    $totalCloud += $sum.Cloud
    $notRead.AddRange($sum.Unreadable)
}
$outOfTime = ($notMeasured -gt 0) -or (@($rows | Where-Object { $_.Partial }).Count -gt 0)

$sorted = @($rows | Sort-Object -Property @{ Expression = 'Bytes'; Descending = $true }, Name)
$shown = @($sorted | Select-Object -First $Top)
Write-Output ('== Folders in {0}, largest first ==' -f $root)
Write-Output ('{0,12} {1,10} {2,9} {3,9}  {4}' -f 'Size', 'Files', 'Folders', 'Not read', 'Folder')
foreach ($row in $shown) {
    $name = $row.Name
    if ($row.Partial) { $name += '  (not finished: more is in it)' }
    Write-Output ('{0,12} {1,10:N0} {2,9:N0} {3,9:N0}  {4}' -f (Format-Size $row.Bytes), $row.Files, $row.Folders, $row.NotRead, $name)
}
if ($sorted.Count -gt $shown.Count) {
    $rest = @($sorted | Select-Object -Skip $Top)
    $restBytes = ($rest | Measure-Object -Property Bytes -Sum).Sum
    Write-Output ('{0,12} {1,10} {2,9} {3,9}  ({4} more, smaller)' -f (Format-Size $restBytes), '', '', '', $rest.Count)
}
Write-Output ''

Write-Output '== Summary =='
Write-Output ('Size:           {0}' -f (Format-Size $totalBytes))
Write-Output ('Files:          {0:N0}' -f $totalFiles)
Write-Output ('Folders:        {0:N0}' -f $totalFolders)
Write-Output ('Time taken:     {0} s' -f [math]::Round($clock.Elapsed.TotalSeconds))
$volume = $null
if ($root -match '^([A-Za-z]):\\$') {
    # What the whole drive holds, to set beside what was measured.
    try {
        $driveInfo = [System.IO.DriveInfo]::new($Matches[1])
        $volume = [pscustomobject]@{ DeviceID = $Matches[1].ToUpperInvariant() + ':'; Size = $driveInfo.TotalSize; FreeSpace = $driveInfo.TotalFreeSpace }
    } catch {
        $volume = $null
    }
    if ($volume -and $volume.Size -gt 0) {
        Write-Output ('Volume {0}       {1} in use of {2}, {3} free.' -f $volume.DeviceID, (Format-Size ($volume.Size - $volume.FreeSpace)), (Format-Size $volume.Size), (Format-Size $volume.FreeSpace))
        if ($totalBytes -gt ($volume.Size - $volume.FreeSpace)) {
            Write-Output '                The folders add up to more than is in use: a file with several names (a hard link,'
            Write-Output '                as most files in Windows\WinSxS are) counts once for each name.'
        }
    } else {
        $volume = $null
    }
}
if ($totalLinks -gt 0) {
    Write-Output ('Not followed:   {0:N0} (junctions, symbolic links and mounted volumes)' -f $totalLinks)
}
if ($totalCloud -gt 0) {
    Write-Output ('Only in cloud:  {0:N0} (files and folders that are not on this disk, so not counted)' -f $totalCloud)
}
if ($notRead.Count -gt 0) {
    Write-Output ('Not read:       {0:N0} (folders that could not be opened; what is in them is not in the sizes)' -f $notRead.Count)
    $notRead | Select-Object -First 10 | ForEach-Object { Write-Output ('  ' + $_) }
    if ($notRead.Count -gt 10) { Write-Output ('  ... and {0:N0} more.' -f ($notRead.Count - 10)) }
}
if ($outOfTime) {
    Write-Output ('Out of time:    the walk was stopped after {0} minutes; folders not started: {1}, and those marked are larger than shown.' -f [math]::Round($budgetSeconds / 60), $notMeasured)
}
Write-Output ''

$incomplete = if ($outOfTime) { ' The walk ran out of time: measure a folder further down.' } else { '' }
if ($totalFiles -eq 0) {
    Write-Output ('Result: {0} holds no files that could be counted.{1}' -f $root, $incomplete)
    exit 0
}
$largest = $sorted[0]
$largestName = if ($largest -eq $rows[0]) { 'the files directly in it' } else { 'the folder ' + $largest.Name }
if ($volume) {
    Write-Output ('Result: {0} has {1} in use; the largest part is {2}, with {3}.{4}' -f $volume.DeviceID, (Format-Size ($volume.Size - $volume.FreeSpace)), $largestName, (Format-Size $largest.Bytes), $incomplete)
} else {
    Write-Output ('Result: {0} holds {1}; the largest part is {2}, with {3}.{4}' -f $root, (Format-Size $totalBytes), $largestName, (Format-Size $largest.Bytes), $incomplete)
}
exit 0
