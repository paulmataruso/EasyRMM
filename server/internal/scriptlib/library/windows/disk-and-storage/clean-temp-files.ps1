<#
.SYNOPSIS
Deletes old files from the Windows temp folder and every profile's temp folder, and empties the Delivery Optimization cache.

.DESCRIPTION
EasyRMM built-in script win.disk.clean-temp-files. Changes the computer: temporary files that were neither created nor
written in the last -Days days are deleted, with the folders that are left empty, and the Delivery Optimization cache
is emptied. Log and dump files are kept, links are never followed, and files in use are left and counted. Nothing
else is touched and no restart is needed. With -WhatIf it only says what it would do.
Exit code 0: the clean-up ran (or would). Exit code 1: it could not run.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'
if ($WhatIfPreference) {
    # Loading a module is not a change: without this, -WhatIf would also speak for every alias the module sets.
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    $WhatIfPreference = $true
}
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

# File attributes as Windows numbers them.
$readOnlyBit = 0x1
$folderBit = 0x10
$reparseBit = 0x400

$cutoff = [datetime]::UtcNow.AddDays(-$Days)

# No built-in script removes logs or crash dumps, wherever they lie.
$keptExtensions = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($extension in '.log', '.etl', '.evtx', '.dmp', '.mdmp', '.hdmp', '.wer') { [void]$keptExtensions.Add($extension) }

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [math]::Ceiling($Bytes / 1KB)
}

# Windows reads a path longer than 260 characters only in its long form, \\?\C:\...
function ConvertTo-LongPath {
    param([string]$Folder)
    if ($Folder.StartsWith('\\?\')) { return $Folder }
    return '\\?\' + $Folder
}

# True when the folder, or one of the folders above it up to (not including) $Below, is a junction or another
# reparse point: such a temp folder may lead anywhere, and nothing is deleted through it.
function Test-ReparsePath {
    param([string]$Folder, [string]$Below)
    $current = $Folder.TrimEnd('\')
    $stop = $Below.TrimEnd('\')
    while ($current.Length -gt $stop.Length) {
        try {
            if (([int][System.IO.File]::GetAttributes($current)) -band $reparseBit) { return $true }
        } catch {
            return $true
        }
        $current = Split-Path -Path $current -Parent
    }
    return $false
}

# Lists what is old enough to delete in one temp folder, without changing anything.
function Get-OldFile {
    param([string]$Folder)
    $old = New-Object 'System.Collections.Generic.List[object]'
    $oldFolders = New-Object 'System.Collections.Generic.List[string]'
    [long]$oldBytes = 0
    [long]$newer = 0
    [long]$logs = 0
    [long]$links = 0
    [long]$unreadable = 0
    # Each entry is a folder and whether it was created after the cutoff. What lies in such a folder is kept, old
    # dates or not: a program that unpacks an archive gives its files the dates they had in the archive.
    $stack = New-Object 'System.Collections.Generic.Stack[object]'
    $stack.Push(@((ConvertTo-LongPath $Folder), $false))
    while ($stack.Count -gt 0) {
        $item = $stack.Pop()
        $current = $item[0]
        $fresh = $item[1]
        try {
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                $attributes = [int]$entry.Attributes
                if ($attributes -band $reparseBit) {
                    $links++
                } elseif ($attributes -band $folderBit) {
                    $isFresh = $fresh -or ($entry.CreationTimeUtc -ge $cutoff)
                    if (-not $isFresh -and $entry.LastWriteTimeUtc -lt $cutoff) { $oldFolders.Add($entry.FullName) }
                    $stack.Push(@($entry.FullName, $isFresh))
                } elseif ($fresh -or $entry.CreationTimeUtc -ge $cutoff -or $entry.LastWriteTimeUtc -ge $cutoff) {
                    $newer++
                } elseif ($keptExtensions.Contains($entry.Extension)) {
                    $logs++
                } else {
                    $old.Add([pscustomobject]@{ File = $entry.FullName; Folder = $current; Bytes = $entry.Length; ReadOnly = (($attributes -band $readOnlyBit) -ne 0) })
                    $oldBytes += $entry.Length
                }
            }
        } catch {
            $unreadable++
        }
    }
    [pscustomobject]@{
        Old        = $old
        OldFolders = $oldFolders
        OldBytes   = $oldBytes
        Newer      = $newer
        Logs       = $logs
        Links      = $links
        Unreadable = $unreadable
    }
}

# The temp folders: Windows' own, and the one in every profile, signed in or not.
$windowsTemp = Join-Path $env:SystemRoot 'Temp'
$places = New-Object 'System.Collections.Generic.List[object]'
$places.Add([pscustomobject]@{ Folder = $windowsTemp; Below = $env:SystemRoot })
$profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
foreach ($key in @(Get-ChildItem -LiteralPath $profileList -ErrorAction SilentlyContinue)) {
    $profilePath = [string](Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
    if ($profilePath -notmatch '^[A-Za-z]:\\') { continue }
    $profilePath = $profilePath.TrimEnd('\')
    $temp = Join-Path $profilePath 'AppData\Local\Temp'
    if ($temp -eq $windowsTemp) { continue }
    if (@($places | Where-Object { $_.Folder -eq $temp }).Count -gt 0) { continue }
    $places.Add([pscustomobject]@{ Folder = $temp; Below = $profilePath })
}

$driveName = $env:SystemDrive.Substring(0, 1)
$freeBefore = [System.IO.DriveInfo]::new($driveName).AvailableFreeSpace
$dryRun = [bool]$WhatIfPreference

Write-Output ('Files that were neither created nor written in the last {0} days are deleted. Log and dump files are kept.' -f $Days)
Write-Output ''
Write-Output '== Temporary files =='

$rows = New-Object 'System.Collections.Generic.List[object]'
[long]$totalDeleted = 0
[long]$totalFreed = 0
[long]$totalFailed = 0
[long]$totalWould = 0
[long]$totalWouldBytes = 0
$skipped = New-Object 'System.Collections.Generic.List[string]'
foreach ($place in $places) {
    if (-not [System.IO.Directory]::Exists($place.Folder)) { continue }
    if (Test-ReparsePath $place.Folder $place.Below) {
        $skipped.Add($place.Folder)
        continue
    }
    $scan = Get-OldFile $place.Folder
    [long]$deleted = 0
    [long]$freed = 0
    [long]$failed = 0
    $totalWould += $scan.Old.Count
    $totalWouldBytes += $scan.OldBytes
    if ($scan.Old.Count -gt 0 -and $PSCmdlet.ShouldProcess($place.Folder, ('delete {0} old temporary files' -f $scan.Old.Count))) {
        $checkedFolder = ''
        $folderIsLink = $false
        foreach ($file in $scan.Old) {
            # A folder that became a link since it was listed is left alone.
            if ($file.Folder -ne $checkedFolder) {
                $checkedFolder = $file.Folder
                try { $folderIsLink = (([int][System.IO.File]::GetAttributes($checkedFolder)) -band $reparseBit) -ne 0 } catch { $folderIsLink = $true }
            }
            if ($folderIsLink) {
                $failed++
                continue
            }
            try {
                if ($file.ReadOnly) { [System.IO.File]::SetAttributes($file.File, [System.IO.FileAttributes]::Normal) }
                [System.IO.File]::Delete($file.File)
                $deleted++
                $freed += $file.Bytes
            } catch {
                $failed++
            }
        }
        # Folders that were old and are now empty, the deepest first. Deleting without "recursive" refuses a folder
        # that still holds something.
        foreach ($folder in @($scan.OldFolders | Sort-Object -Property Length -Descending)) {
            try { [System.IO.Directory]::Delete($folder) } catch { $null = $_ }
        }
    }
    $totalDeleted += $deleted
    $totalFreed += $freed
    $totalFailed += $failed
    $rows.Add([pscustomobject]@{
            Place   = $place.Folder
            Old     = $scan.Old.Count
            Bytes   = $scan.OldBytes
            Deleted = $deleted
            Freed   = $freed
            Failed  = $failed
            Newer   = $scan.Newer
            Logs    = $scan.Logs
            Links   = $scan.Links
            NoRead  = $scan.Unreadable
        })
}

if ($dryRun) {
    Write-Output ('{0,12} {1,9} {2,11} {3,10} {4,6}  {5}' -f 'Would free', 'Files', 'Kept: newer', 'Kept: logs', 'Links', 'Folder')
    foreach ($row in $rows) {
        Write-Output ('{0,12} {1,9:N0} {2,11:N0} {3,10:N0} {4,6:N0}  {5}' -f (Format-Size $row.Bytes), $row.Old, $row.Newer, $row.Logs, $row.Links, $row.Place)
    }
} else {
    Write-Output ('{0,12} {1,9} {2,9} {3,11} {4,10} {5,6}  {6}' -f 'Freed', 'Deleted', 'Left', 'Kept: newer', 'Kept: logs', 'Links', 'Folder')
    foreach ($row in $rows) {
        Write-Output ('{0,12} {1,9:N0} {2,9:N0} {3,11:N0} {4,10:N0} {5,6:N0}  {6}' -f (Format-Size $row.Freed), $row.Deleted, $row.Failed, $row.Newer, $row.Logs, $row.Links, $row.Place)
    }
    if ($totalFailed -gt 0) {
        Write-Output 'Left: old files that could not be deleted, because a program has them open or they are protected.'
    }
}
foreach ($folder in $skipped) {
    Write-Output ('Left alone, because it is a link to somewhere else: {0}' -f $folder)
}
$noRead = ($rows | Measure-Object -Property NoRead -Sum).Sum
if ($noRead -gt 0) {
    Write-Output ('Folders that could not be read, and were left as they are: {0}' -f $noRead)
}
Write-Output ''

Write-Output '== Delivery Optimization cache =='
# The Delivery Optimization service is asked on a second thread and waited for no longer than this: a service that
# does not answer must not hold the script until its run time is up.
$cacheSeconds = 120
$script:Asking = $null
function Invoke-CacheCommand {
    # Runs one Delivery Optimization command with its parameters; throws when it failed or did not answer in time.
    param([string]$Command, [hashtable]$Parameters = @{})
    if ($null -eq $script:Asking) {
        $script:Asking = [runspacefactory]::CreateRunspace()
        $script:Asking.Open()
    }
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $cacheSeconds)) {
        throw ('Windows did not answer in {0} seconds' -f $cacheSeconds)
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        throw $inner.Message
    } finally {
        $shell.Dispose()
    }
}
function Get-CacheSize {
    [long](Invoke-CacheCommand 'Get-DeliveryOptimizationPerfSnap' @{ ErrorAction = 'Stop'; WarningAction = 'SilentlyContinue' }).CacheSizeBytes
}
# Downloads of Windows updates and Store apps that are kept to share with other computers. Windows fetches again
# what it needs.
$cacheNote = ''
$cacheBefore = $null
$cacheFreed = 0
if (-not (Get-Command -Name Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue)) {
    Write-Output 'This Windows has no command to empty it. It was left alone.'
} else {
    try { $cacheBefore = Get-CacheSize } catch { $cacheBefore = $null }
    $held = if ($null -eq $cacheBefore) { 'Windows did not say how much it holds.' } else { 'It holds {0}.' -f (Format-Size $cacheBefore) }
    Write-Output $held
    if ($cacheBefore -eq 0) {
        Write-Output 'There is nothing to empty.'
        $cacheNote = ' The Delivery Optimization cache was empty already.'
    } elseif ($PSCmdlet.ShouldProcess('the Delivery Optimization cache', 'empty')) {
        try {
            # The command reports to the screen in its own words; this script says what happened instead.
            $null = Invoke-CacheCommand 'Delete-DeliveryOptimizationCache' @{ Force = $true; ErrorAction = 'Stop'; WarningAction = 'SilentlyContinue' }
            $cacheAfter = $null
            try { $cacheAfter = Get-CacheSize } catch { $cacheAfter = $null }
            if ($null -ne $cacheBefore -and $null -ne $cacheAfter) { $cacheFreed = [math]::Max(0, $cacheBefore - $cacheAfter) }
            $now = if ($null -eq $cacheAfter) { '' } else { ' It now holds {0}.' -f (Format-Size $cacheAfter) }
            Write-Output ('It was emptied.{0}' -f $now)
            $cacheNote = ' The Delivery Optimization cache was emptied.'
        } catch {
            Write-Output ('It could not be emptied: {0}' -f $_.Exception.Message)
            $cacheNote = ' The Delivery Optimization cache could not be emptied.'
        }
    } else {
        Write-Output 'It would be emptied.'
        $cacheNote = ' The Delivery Optimization cache would be emptied.'
    }
}
Write-Output ''

if ($dryRun) {
    Write-Output ('Result: nothing was changed (dry run). {0:N0} temporary files of {1} would be deleted.{2}' -f $totalWould, (Format-Size $totalWouldBytes), $cacheNote)
    exit 0
}
$freeAfter = [System.IO.DriveInfo]::new($driveName).AvailableFreeSpace
Write-Output ('Free space on {0} before: {1}, now: {2}.' -f $env:SystemDrive, (Format-Size $freeBefore), (Format-Size $freeAfter))
Write-Output ''
$left = if ($totalFailed -gt 0) { ' Old files left because they are in use or protected: {0:N0}.' -f $totalFailed } else { '' }
Write-Output ('Result: {0:N0} temporary files deleted, {1} freed.{2}{3}' -f $totalDeleted, (Format-Size ($totalFreed + $cacheFreed)), $cacheNote, $left)
exit 0
