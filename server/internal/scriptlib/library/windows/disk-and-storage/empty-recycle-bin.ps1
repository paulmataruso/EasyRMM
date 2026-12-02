<#
.SYNOPSIS
Empties the recycle bin of every user on every fixed drive, and reports the space that freed.

.DESCRIPTION
EasyRMM built-in script win.disk.empty-recycle-bin. Changes the computer: everything in the recycle bin of every user,
on every fixed drive, is deleted for good. Nothing else is touched and no restart is needed. With -WhatIf it only
says what it would do.
Exit code 0: the recycle bins were emptied (or would be). Exit code 1: something in a recycle bin could not be deleted.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# File attributes as Windows numbers them.
$readOnlyBit = 0x1
$folderBit = 0x10
$reparseBit = 0x400

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [math]::Ceiling($Bytes / 1KB)
}

function Format-Count {
    param([long]$Number)
    if ($Number -eq 1) { return '1 item' }
    return '{0:N0} items' -f $Number
}

# Paths are handed to Windows in their long form, \\?\C:\..., so that a thrown-away folder deeper than 260
# characters is deleted too; they are shown without it.
function ConvertFrom-LongPath {
    param([string]$Folder)
    if ($Folder.StartsWith('\\?\')) { return $Folder.Substring(4) }
    return $Folder
}

# The size of one thing in a recycle bin: a file, or a folder with all that is in it. Links are not followed.
function Measure-Entry {
    param($Entry)
    $attributes = [int]$Entry.Attributes
    if ($attributes -band $reparseBit) { return [long]0 }
    if (-not ($attributes -band $folderBit)) { return [long]$Entry.Length }
    [long]$bytes = 0
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Entry.FullName)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($child in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                $childAttributes = [int]$child.Attributes
                if (-not ($childAttributes -band $reparseBit)) {
                    if ($childAttributes -band $folderBit) { $stack.Push($child.FullName) } else { $bytes += $child.Length }
                }
            }
        } catch {
            # What cannot be read is not counted; whether it could be deleted shows afterwards.
            $null = $_
        }
    }
    return $bytes
}

# The three below delete as far as they can. What is left in the recycle bin afterwards is what counts as failed.
function Remove-File {
    param([string]$File, [int]$Attributes)
    try {
        if ($Attributes -band $readOnlyBit) { [System.IO.File]::SetAttributes($File, [System.IO.FileAttributes]::Normal) }
        [System.IO.File]::Delete($File)
    } catch {
        $null = $_
    }
}

# Removes a link itself. What it points to is never touched.
function Remove-FolderLink {
    param([string]$Folder)
    try { [System.IO.Directory]::Delete($Folder, $false) } catch { $null = $_ }
}

# Deletes one thing in a recycle bin for good. A thrown-away folder is emptied from the bottom up; a junction or
# another link in it is removed as the link it is, and never entered.
function Remove-Entry {
    param($Entry)
    $attributes = [int]$Entry.Attributes
    if (-not ($attributes -band $folderBit)) {
        Remove-File $Entry.FullName $attributes
        return
    }
    if ($attributes -band $reparseBit) {
        Remove-FolderLink $Entry.FullName
        return
    }
    $visited = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Entry.FullName)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            # Looked at again at the last moment: a folder that has become a link is not entered.
            if (([int][System.IO.File]::GetAttributes($current)) -band $reparseBit) {
                Remove-FolderLink $current
                continue
            }
            $visited.Add($current)
            foreach ($child in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                $childAttributes = [int]$child.Attributes
                if (-not ($childAttributes -band $folderBit)) {
                    Remove-File $child.FullName $childAttributes
                } elseif ($childAttributes -band $reparseBit) {
                    Remove-FolderLink $child.FullName
                } else {
                    $stack.Push($child.FullName)
                }
            }
        } catch {
            $null = $_
        }
    }
    # A folder is listed after the folder it is in, so the list backwards is the bottom first.
    for ($i = $visited.Count - 1; $i -ge 0; $i--) {
        try {
            [System.IO.File]::SetAttributes($visited[$i], [System.IO.FileAttributes]::Normal)
            [System.IO.Directory]::Delete($visited[$i], $false)
        } catch {
            $null = $_
        }
    }
}

function Get-AccountName {
    param([string]$Sid)
    try {
        return ([System.Security.Principal.SecurityIdentifier]::new($Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        return $Sid + ' (account not known here)'
    }
}

# What a recycle bin holds: Windows names every thrown-away thing $R..., with a small $I... file that says what it
# was. Anything else in the folder (desktop.ini) is not content and stays.
function Get-BinEntry {
    param([string]$Folder)
    try {
        foreach ($entry in [System.IO.DirectoryInfo]::new($Folder).EnumerateFileSystemInfos()) {
            if ($entry.Name -like '$R*' -or $entry.Name -like '$I*') { $entry }
        }
    } catch {
        $script:Unreadable++
    }
}

# How many things were thrown away: a $R and its $I are one.
function Get-ItemCount {
    param($Entries)
    @($Entries | ForEach-Object { $_.Name.Substring(2) } | Sort-Object -Unique).Count
}

$script:Unreadable = 0
$dryRun = [bool]$WhatIfPreference
$rows = New-Object 'System.Collections.Generic.List[object]'
$linked = New-Object 'System.Collections.Generic.List[string]'
$drives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq [System.IO.DriveType]::Fixed -and $_.IsReady } | Sort-Object -Property Name)

Write-Output '== Recycle bins =='
foreach ($drive in $drives) {
    $driveName = $drive.Name.TrimEnd('\')
    $binRoot = $drive.RootDirectory.FullName + '$Recycle.Bin'
    if ([System.IO.Directory]::Exists('\\?\' + $binRoot)) {
        $binRoot = '\\?\' + $binRoot
    } elseif (-not [System.IO.Directory]::Exists($binRoot)) {
        continue
    }
    if (([int][System.IO.File]::GetAttributes($binRoot)) -band $reparseBit) {
        $linked.Add((ConvertFrom-LongPath $binRoot))
        continue
    }
    # On NTFS and ReFS every user has a folder of their own, named by their security identifier. On FAT and exFAT
    # there is one recycle bin for everybody.
    $bins = New-Object 'System.Collections.Generic.List[object]'
    $bins.Add([pscustomobject]@{ Folder = $binRoot; User = '(everyone)' })
    try {
        foreach ($entry in [System.IO.DirectoryInfo]::new($binRoot).EnumerateFileSystemInfos()) {
            $attributes = [int]$entry.Attributes
            if (($attributes -band $folderBit) -and $entry.Name -match '^S-1-\d+(-\d+)+$') {
                if ($attributes -band $reparseBit) {
                    $linked.Add((ConvertFrom-LongPath $entry.FullName))
                } else {
                    $bins.Add([pscustomobject]@{ Folder = $entry.FullName; User = (Get-AccountName $entry.Name) })
                }
            }
        }
    } catch {
        $script:Unreadable++
    }
    foreach ($bin in $bins) {
        $entries = @(Get-BinEntry $bin.Folder)
        if ($entries.Count -eq 0) { continue }
        $items = Get-ItemCount $entries
        [long]$before = 0
        foreach ($entry in $entries) { $before += Measure-Entry $entry }
        [long]$freed = 0
        $left = 0
        $target = 'the recycle bin of {0} on {1}' -f $bin.User, $driveName
        if ($PSCmdlet.ShouldProcess($target, ('delete {0} for good' -f (Format-Count $items)))) {
            foreach ($entry in $entries) { Remove-Entry $entry }
            $remaining = @(Get-BinEntry $bin.Folder)
            [long]$after = 0
            foreach ($entry in $remaining) { $after += Measure-Entry $entry }
            $left = Get-ItemCount $remaining
            $freed = [math]::Max(0, $before - $after)
        }
        $rows.Add([pscustomobject]@{ Drive = $driveName; User = $bin.User; Items = $items; Bytes = $before; Freed = $freed; Left = $left })
    }
}

if ($rows.Count -eq 0) {
    Write-Output 'Every recycle bin is empty.'
} elseif ($dryRun) {
    Write-Output ('{0,12} {1,7}  {2,-5}  {3}' -f 'Would free', 'Items', 'Drive', 'User')
    foreach ($row in $rows) {
        Write-Output ('{0,12} {1,7:N0}  {2,-5}  {3}' -f (Format-Size $row.Bytes), $row.Items, $row.Drive, $row.User)
    }
} else {
    Write-Output ('{0,12} {1,7} {2,6}  {3,-5}  {4}' -f 'Freed', 'Items', 'Left', 'Drive', 'User')
    foreach ($row in $rows) {
        Write-Output ('{0,12} {1,7:N0} {2,6:N0}  {3,-5}  {4}' -f (Format-Size $row.Freed), $row.Items, $row.Left, $row.Drive, $row.User)
    }
}
foreach ($folder in $linked) {
    Write-Output ('Left alone, because it is a link to somewhere else: {0}' -f $folder)
}
if ($script:Unreadable -gt 0) {
    Write-Output ('Recycle bin folders that could not be read: {0}' -f $script:Unreadable)
}
Write-Output ''

$totalItems = ($rows | Measure-Object -Property Items -Sum).Sum
$totalBytes = ($rows | Measure-Object -Property Bytes -Sum).Sum
$totalFreed = ($rows | Measure-Object -Property Freed -Sum).Sum
$totalLeft = ($rows | Measure-Object -Property Left -Sum).Sum
$unread = if ($script:Unreadable -gt 0) { ' Recycle bin folders that could not be read: {0}.' -f $script:Unreadable } else { '' }
if ($dryRun) {
    if ($rows.Count -eq 0) {
        Write-Output ('Result: nothing was changed (dry run). The recycle bins are empty: there is nothing to delete.{0}' -f $unread)
    } else {
        Write-Output ('Result: nothing was changed (dry run). {0} of {1} would be deleted for good.{2}' -f (Format-Count $totalItems), (Format-Size $totalBytes), $unread)
    }
    exit 0
}
if ($totalLeft -gt 0) {
    Write-Output ('Result: {0} freed, but {1:N0} of {2} could not be deleted: a program has it open, or access was refused.{3}' -f (Format-Size $totalFreed), $totalLeft, (Format-Count $totalItems), $unread)
    exit 1
}
if ($script:Unreadable -gt 0) {
    Write-Output ('Result: not every recycle bin could be emptied.{0} Deleted for good: {1}, {2} freed.' -f $unread, (Format-Count $totalItems), (Format-Size $totalFreed))
    exit 1
}
if ($rows.Count -eq 0) {
    Write-Output 'Result: the recycle bins were empty already; nothing was deleted.'
    exit 0
}
Write-Output ('Result: the recycle bins were emptied: {0} deleted for good, {1} freed.' -f (Format-Count $totalItems), (Format-Size $totalFreed))
exit 0
