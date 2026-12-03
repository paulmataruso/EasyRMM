<#
.SYNOPSIS
Clears the cache folders of Chrome, Edge and Firefox in every user's profile, and reports the space that freed.

.DESCRIPTION
EasyRMM built-in script win.repair.clear-browser-caches. Changes the computer: the files in the cache folders of
Google Chrome, Microsoft Edge and Mozilla Firefox are deleted, in every user's profile. Cookies, history, saved
passwords, open tabs and settings are not touched: only folders that hold nothing but copies the browser fetches
again. A browser that is running for a user is skipped for that user. No restart is needed. With -WhatIf it only
says what it would do.
Exit code 0: the caches were cleared (or would be), or there was nothing to clear. Exit code 1: nothing could be
cleared, because every cache found belongs to a browser that is running.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param()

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

# The size of what a folder holds. Links are not followed.
function Measure-Folder {
    param([string]$Folder)
    [long]$bytes = 0
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $stack.Push($Folder)
    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($entry in [System.IO.DirectoryInfo]::new($current).EnumerateFileSystemInfos()) {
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

# Deletes what a folder holds, as far as it can, and keeps the folder. A link in it is removed as the link it is
# and never entered. Files a program still has open stay; what stays shows in the size afterwards.
function Clear-Folder {
    param([string]$Folder)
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

# Who runs which browser now, as "<user's security identifier>|<program>". Asking for a process's owner only
# reads; the question is asked on the second thread, which does not know of -WhatIf.
function Get-RunningBrowser {
    $running = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $filter = "Name = 'chrome.exe' OR Name = 'msedge.exe' OR Name = 'firefox.exe'"
    foreach ($process in @(Invoke-Asking 'Get-CimInstance' @{ ClassName = 'Win32_Process'; Filter = $filter })) {
        if ($script:NoAnswer) { break }
        $owner = Invoke-Asking 'Invoke-CimMethod' @{ InputObject = $process; MethodName = 'GetOwnerSid' }
        if ($script:NoAnswer) { break }
        # A process that ended meanwhile no longer holds anything open: no answer, no owner.
        if ($owner -and $owner.Sid) { [void]$running.Add(('{0}|{1}' -f $owner.Sid, $process.Name)) }
    }
    , $running
}

# The cache folders of one browser in one profile. Chrome and Edge keep a set per browser profile ("Default",
# "Profile 1"), each marked by its Preferences file, and a few for all of them. Firefox keeps its cache apart from
# the profile's data, under the local application data.
function Get-CacheFolder {
    param([string]$ProfileFolder, [string]$Browser)
    $local = Join-Path $ProfileFolder 'AppData\Local'
    if ($Browser -eq 'Firefox') {
        $root = Join-Path $local 'Mozilla\Firefox\Profiles'
        if (-not [System.IO.Directory]::Exists($root)) { return }
        foreach ($one in [System.IO.Directory]::GetDirectories($root)) {
            foreach ($name in 'cache2', 'startupCache') { Join-Path $one $name }
        }
        return
    }
    $root = if ($Browser -eq 'Chrome') { Join-Path $local 'Google\Chrome\User Data' } else { Join-Path $local 'Microsoft\Edge\User Data' }
    if (-not [System.IO.Directory]::Exists($root)) { return }
    foreach ($name in 'ShaderCache', 'GrShaderCache', 'GraphiteDawnCache') { Join-Path $root $name }
    foreach ($one in [System.IO.Directory]::GetDirectories($root)) {
        if (-not [System.IO.File]::Exists((Join-Path $one 'Preferences'))) { continue }
        foreach ($name in 'Cache', 'Code Cache', 'GPUCache', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache') { Join-Path $one $name }
    }
}

$programs = @{ Chrome = 'chrome.exe'; Edge = 'msedge.exe'; Firefox = 'firefox.exe' }
$dryRun = [bool]$WhatIfPreference
$running = Get-RunningBrowser
if ($script:NoAnswer) {
    Write-Output ('Result: nothing was changed: Windows did not answer in {0} seconds when asked which browsers are running, so it is not safe to clear their caches.' -f $askSeconds)
    exit 1
}
$rows = New-Object 'System.Collections.Generic.List[object]'
[long]$totalFreed = 0
[long]$totalWould = 0
$cleared = 0
$skipped = 0

Write-Output '== Browser caches =='
foreach ($person in @(Get-PersonProfile | Sort-Object -Property Name)) {
    foreach ($browser in 'Chrome', 'Edge', 'Firefox') {
        $folders = @(Get-CacheFolder $person.Folder $browser | Where-Object { [System.IO.Directory]::Exists($_) })
        if ($folders.Count -eq 0) { continue }
        $safe = @($folders | Where-Object { -not (Test-ReparsePath $_ $person.Folder) })
        $links = $folders.Count - $safe.Count
        [long]$before = 0
        foreach ($folder in $safe) { $before += Measure-Folder $folder }
        $state = ''
        [long]$freed = 0
        if ($running.Contains(('{0}|{1}' -f $person.Sid, $programs[$browser]))) {
            $state = 'skipped: the browser is running'
            $skipped++
        } elseif ($before -eq 0) {
            $state = 'empty already'
        } elseif ($PSCmdlet.ShouldProcess(('the {0} cache of {1}' -f $browser, $person.Name), ('delete {0} of cached files' -f (Format-Size $before)))) {
            foreach ($folder in $safe) { Clear-Folder $folder }
            [long]$after = 0
            foreach ($folder in $safe) { $after += Measure-Folder $folder }
            $freed = [math]::Max(0, $before - $after)
            $totalFreed += $freed
            $cleared++
            $state = if ($after -gt 0) { 'cleared, but {0} is in use and stayed' -f (Format-Size $after) } else { 'cleared' }
        } else {
            $totalWould += $before
            $cleared++
            $state = 'would be cleared'
        }
        if ($links -gt 0) { $state += '; {0} folders are links and were left alone' -f $links }
        $rows.Add([pscustomobject]@{ User = $person.Name; Browser = $browser; Size = $before; Freed = $freed; State = $state })
    }
}

if ($rows.Count -eq 0) {
    Write-Output 'No profile on this computer has a Chrome, Edge or Firefox cache.'
    Write-Output ''
    Write-Output 'Result: there is nothing to clear: no user has a Chrome, Edge or Firefox cache here.'
    exit 0
}
if ($dryRun) {
    Write-Output ('{0,12}  {1,-8} {2,-24} {3}' -f 'Cache size', 'Browser', 'User', 'What would happen')
    foreach ($row in $rows) { Write-Output ('{0,12}  {1,-8} {2,-24} {3}' -f (Format-Size $row.Size), $row.Browser, $row.User, $row.State) }
} else {
    Write-Output ('{0,12} {1,12}  {2,-8} {3,-24} {4}' -f 'Cache size', 'Freed', 'Browser', 'User', 'What happened')
    foreach ($row in $rows) { Write-Output ('{0,12} {1,12}  {2,-8} {3,-24} {4}' -f (Format-Size $row.Size), (Format-Size $row.Freed), $row.Browser, $row.User, $row.State) }
}
Write-Output ''
Write-Output 'Cookies, history, saved passwords, open tabs and settings were not touched.'
if ($skipped -gt 0) {
    Write-Output 'A browser that is running keeps its cache open: close it for that user (Edge also runs unseen, to start faster) and run this again.'
}
Write-Output ''

$skippedText = if ($skipped -gt 0) { ' Skipped because the browser is running: {0}.' -f $skipped } else { '' }
if ($dryRun) {
    Write-Output ('Result: nothing was changed (dry run). Caches that would be cleared: {0}, {1} together.{2}' -f $cleared, (Format-Size $totalWould), $skippedText)
    exit 0
}
if ($cleared -eq 0 -and $skipped -gt 0) {
    Write-Output ('Result: nothing was cleared: every cache found belongs to a browser that is running.{0}' -f $skippedText)
    exit 1
}
if ($cleared -eq 0) {
    Write-Output 'Result: the caches found were empty already; nothing was deleted.'
    exit 0
}
Write-Output ('Result: browser caches cleared: {0}, {1} freed.{2}' -f $cleared, (Format-Size $totalFreed), $skippedText)
exit 0
