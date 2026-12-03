<#
.SYNOPSIS
Clears the Microsoft Teams cache in every user's profile, for the new Teams and for classic Teams.

.DESCRIPTION
EasyRMM built-in script win.repair.clear-teams-cache. Changes the computer: the cache of the new Microsoft Teams and
of classic Teams is deleted in every user's profile. Teams builds it again when it starts; a user may have to sign
in again. Background pictures a user added, and Teams' logs, are kept. A profile where Teams is running is skipped, unless
-CloseTeams, which first closes Teams for that user. No restart is needed. With -WhatIf it only says what it would
do.
Exit code 0: the caches were cleared (or would be), or there was nothing to clear. Exit code 1: nothing could be
cleared, because Teams is running for every user who has a cache.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$CloseTeams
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

# A second place to run the questions about processes in, waited for no longer than this: Windows' management
# service can stop answering, and a script that waits for it would hold until its run time is up.
$askSeconds = 90
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Asking {
    # Runs one cmdlet with its parameters on the second thread. Returns what it gave, or sets $script:NoAnswer when
    # nothing came in time (the command is then left where it hangs; it ends with the script). A failed command
    # gives nothing.
    param([string]$Command, [hashtable]$Parameters = @{})
    $script:NoAnswer = $false
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $askSeconds)) {
        $script:NoAnswer = $true
        return
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $null = $_
    } finally {
        $shell.Dispose()
    }
}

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

# True when the folder, or one of the folders above it up to (not including) $Below, is a junction or another
# link: such a folder may lead anywhere, and nothing is deleted through it.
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

# The size of what a folder holds, without the entries directly in it that are named in $Keep. Links are not
# followed.
function Measure-Folder {
    param([string]$Folder, [string[]]$Keep)
    [long]$bytes = 0
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                if ($current -eq $Folder -and $Keep -contains $entry.Name) { continue }
                $attributes = [int]$entry.Attributes
                if (-not ($attributes -band $reparseBit)) {
                    if ($attributes -band $folderBit) { $stack.Push($entry.FullName) } else { $bytes += $entry.Length }
                }
            }
        } catch {
            # What cannot be read is not counted.
            $null = $_
        }
    }
    return $bytes
}

# Deletes what a folder holds, as far as it can, and keeps the folder and the entries directly in it that are
# named in $Keep. A link in it is removed as the link it is and never entered. Files a program still has open
# stay; what stays shows in the size afterwards.
function Clear-Folder {
    param([string]$Folder, [string[]]$Keep)
    $visited = New-Object 'System.Collections.Generic.List[string]'
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            # Looked at again at the last moment: a folder that has become a link is not entered.
            if (([int][System.IO.File]::GetAttributes($current)) -band $reparseBit) { continue }
            if ($current -ne $Folder) { $visited.Add($current) }
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
                if ($current -eq $Folder -and $Keep -contains $entry.Name) { continue }
                $attributes = [int]$entry.Attributes
                try {
                    if (-not ($attributes -band $folderBit)) {
                        if ($attributes -band $readOnlyBit) { [System.IO.File]::SetAttributes($entry.FullName, [System.IO.FileAttributes]::Normal) }
                        [System.IO.File]::Delete($entry.FullName)
                    } elseif ($attributes -band $reparseBit) {
                        [System.IO.Directory]::Delete($entry.FullName, $false)
                    } else {
                        $stack.Push($entry.FullName)
                    }
                } catch {
                    $null = $_
                }
            }
        } catch {
            $null = $_
        }
    }
    # A folder is listed after the folder it is in, so the list backwards is the bottom first.
    for ($i = $visited.Count - 1; $i -ge 0; $i--) {
        try { [System.IO.Directory]::Delete($visited[$i], $false) } catch { $null = $_ }
    }
}

# The profiles of people: local and domain accounts (S-1-5-21-...) and Microsoft Entra accounts (S-1-12-1-...).
function Get-PersonProfile {
    $list = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    foreach ($key in @(Get-ChildItem -LiteralPath $list -ErrorAction SilentlyContinue)) {
        if ($key.PSChildName -notmatch '^S-1-(5-21|12-1)-') { continue }
        $folder = [string](Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
        if ($folder -notmatch '^[A-Za-z]:\\' -or -not [System.IO.Directory]::Exists($folder)) { continue }
        [pscustomobject]@{ Sid = $key.PSChildName; Folder = $folder.TrimEnd('\'); Name = (Split-Path -Path $folder -Leaf) }
    }
}

# Teams as it runs now: whose it is, which of the two, and its process. Asking for a process's owner only reads;
# the question is asked on the second thread, which does not know of -WhatIf.
function Get-RunningTeams {
    $filter = "Name = 'ms-teams.exe' OR Name = 'Teams.exe'"
    foreach ($process in @(Invoke-Asking 'Get-CimInstance' @{ ClassName = 'Win32_Process'; Filter = $filter })) {
        if ($script:NoAnswer) { return }
        $owner = Invoke-Asking 'Invoke-CimMethod' @{ InputObject = $process; MethodName = 'GetOwnerSid' }
        if ($script:NoAnswer) { return }
        # A process that ended meanwhile no longer holds anything open: no answer, no owner.
        if ($owner -and $owner.Sid) { [pscustomobject]@{ Sid = [string]$owner.Sid; Program = [string]$process.Name; Id = [int]$process.ProcessId } }
    }
}

# Where each Teams keeps its cache, below a profile, and what in that place is cache.
#   The new Teams: everything in its LocalCache folder, as Microsoft describes for resetting it, but for two
#   folders: Backgrounds holds the pictures a user added, which are no cache, and Logs holds Teams' logs, which no
#   built-in script removes.
#   Classic Teams: the cache folders in its roaming folder; its settings and logs beside them stay.
$kinds = @(
    @{ Name = 'new Teams'; Program = 'ms-teams.exe'; Root = 'AppData\Local\Packages\MSTeams_8wekyb3d8bbwe\LocalCache\Microsoft\MSTeams'; Folders = @(''); Keep = @('Backgrounds', 'Logs') },
    @{ Name = 'classic Teams'; Program = 'Teams.exe'; Root = 'AppData\Roaming\Microsoft\Teams'; Keep = @()
        Folders = @('application cache\cache', 'blob_storage', 'Cache', 'Code Cache', 'databases', 'GPUCache', 'IndexedDB', 'Local Storage', 'tmp', 'Service Worker\CacheStorage', 'Service Worker\ScriptCache')
    }
)

$dryRun = [bool]$WhatIfPreference
$running = @(Get-RunningTeams)
if ($script:NoAnswer) {
    Write-Output ('Result: nothing was changed: Windows did not answer in {0} seconds when asked whether Teams is running, so it is not safe to clear its cache.' -f $askSeconds)
    exit 1
}
$rows = New-Object 'System.Collections.Generic.List[object]'
[long]$totalFreed = 0
[long]$totalWould = 0
$cleared = 0
$skipped = 0

Write-Output '== Microsoft Teams caches =='
foreach ($person in @(Get-PersonProfile | Sort-Object -Property Name)) {
    foreach ($kind in $kinds) {
        $root = Join-Path $person.Folder $kind.Root
        if (-not [System.IO.Directory]::Exists($root)) { continue }
        $folders = @($kind.Folders | ForEach-Object { if ($_) { Join-Path $root $_ } else { $root } } | Where-Object { [System.IO.Directory]::Exists($_) })
        if ($folders.Count -eq 0) { continue }
        $safe = @($folders | Where-Object { -not (Test-ReparsePath $_ $person.Folder) })
        $links = $folders.Count - $safe.Count
        [long]$before = 0
        foreach ($folder in $safe) { $before += Measure-Folder $folder $kind.Keep }
        $mine = @($running | Where-Object { $_.Sid -eq $person.Sid -and $_.Program -eq $kind.Program })
        $state = ''
        [long]$freed = 0
        $closed = $false
        if ($mine.Count -gt 0 -and -not $CloseTeams) {
            $state = 'skipped: Teams is running (close it, or use -CloseTeams)'
            $skipped++
        } else {
            if ($mine.Count -gt 0 -and $PSCmdlet.ShouldProcess(('Microsoft Teams of {0}' -f $person.Name), 'close')) {
                foreach ($one in $mine) { Stop-Process -Id $one.Id -Force -ErrorAction SilentlyContinue }
                # Until it has gone, and the windows it draws in with it.
                $deadline = (Get-Date).AddSeconds(20)
                while ((Get-Date) -lt $deadline -and @($mine | Where-Object { Get-Process -Id $_.Id -ErrorAction SilentlyContinue }).Count -gt 0) { Start-Sleep -Milliseconds 500 }
                Start-Sleep -Seconds 3
                $closed = $true
            }
            if ($before -eq 0) {
                $state = 'empty already'
            } elseif ($PSCmdlet.ShouldProcess(('the {0} cache of {1}' -f $kind.Name, $person.Name), ('delete {0} of cached files' -f (Format-Size $before)))) {
                foreach ($folder in $safe) { Clear-Folder $folder $kind.Keep }
                [long]$after = 0
                foreach ($folder in $safe) { $after += Measure-Folder $folder $kind.Keep }
                $freed = [math]::Max(0, $before - $after)
                $totalFreed += $freed
                $cleared++
                $state = if ($after -gt 0) { 'cleared, but {0} is in use and stayed' -f (Format-Size $after) } else { 'cleared' }
            } else {
                $totalWould += $before
                $cleared++
                $state = 'would be cleared'
                if ($mine.Count -gt 0) { $state = 'Teams would be closed and the cache cleared' }
            }
            if ($closed) { $state += '; Teams was closed and has to be started again' }
        }
        if ($links -gt 0) { $state += '; {0} folders are links and were left alone' -f $links }
        $rows.Add([pscustomobject]@{ User = $person.Name; Kind = $kind.Name; Size = $before; Freed = $freed; State = $state })
    }
}

if ($rows.Count -eq 0) {
    Write-Output 'No profile on this computer has a Microsoft Teams cache.'
    Write-Output ''
    Write-Output 'Result: there is nothing to clear: no user has a Microsoft Teams cache here.'
    exit 0
}
if ($dryRun) {
    Write-Output ('{0,12}  {1,-14} {2,-24} {3}' -f 'Cache size', 'Teams', 'User', 'What would happen')
    foreach ($row in $rows) { Write-Output ('{0,12}  {1,-14} {2,-24} {3}' -f (Format-Size $row.Size), $row.Kind, $row.User, $row.State) }
} else {
    Write-Output ('{0,12} {1,12}  {2,-14} {3,-24} {4}' -f 'Cache size', 'Freed', 'Teams', 'User', 'What happened')
    foreach ($row in $rows) { Write-Output ('{0,12} {1,12}  {2,-14} {3,-24} {4}' -f (Format-Size $row.Size), (Format-Size $row.Freed), $row.Kind, $row.User, $row.State) }
}
Write-Output ''
Write-Output 'Teams builds its cache again when it starts. A user whose cache was cleared may have to sign in to Teams again.'
Write-Output ''

$skippedText = if ($skipped -gt 0) { ' Skipped because Teams is running: {0}; run again with -CloseTeams to close it first.' -f $skipped } else { '' }
if ($dryRun) {
    Write-Output ('Result: nothing was changed (dry run). Caches that would be cleared: {0}, {1} together.{2}' -f $cleared, (Format-Size $totalWould), $skippedText)
    exit 0
}
if ($cleared -eq 0 -and $skipped -gt 0) {
    Write-Output ('Result: nothing was cleared: Teams is running for every user who has a cache.{0}' -f $skippedText)
    exit 1
}
if ($cleared -eq 0) {
    Write-Output 'Result: the Teams caches found were empty already; nothing was deleted.'
    exit 0
}
Write-Output ('Result: Teams caches cleared: {0}, {1} freed.{2}' -f $cleared, (Format-Size $totalFreed), $skippedText)
exit 0
