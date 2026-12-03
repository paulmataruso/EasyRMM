<#
.SYNOPSIS
Shows when a Windows update was last installed, and fails when that is longer ago than the limit.

.DESCRIPTION
EasyRMM built-in script win.updates.last-update-check. Read-only.
Looks in Windows Update's history and in the list of hotfixes for the newest update that was installed. What says
nothing about patching is not counted: Microsoft Defender's definition and platform updates, the malicious software
removal tool, drivers and Store apps.
Exit code 0: an update was installed within the limit. Exit code 1: none was, or none is known at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$MaxDays = 45
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

function Get-ErrorCode {
    param($ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($null -ne $exception.InnerException) { $exception = $exception.InnerException }
    '0x{0:X8}' -f $exception.HResult
}

# Updates that come often and say nothing about whether Windows is patched, by their KB numbers: Defender's
# definitions (and those of its forerunners), Defender's and Windows Security's platform, the removal tool.
$notCounted = 'KB2267602', 'KB915597', 'KB2461484', 'KB2310138', 'KB4052623', 'KB5007651', 'KB890830'

$found = @()
$notes = @()

# Windows Update's history: installations (operation 1) that succeeded (result 2) of an update with a KB number.
# Drivers and Store apps have none. The history keeps its dates in UTC.
try {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $total = $searcher.GetTotalHistoryCount()
    if ($total -gt 0) {
        $entries = $searcher.QueryHistory(0, [math]::Min($total, 5000))
        for ($i = 0; $i -lt $entries.Count; $i++) {
            $entry = $entries.Item($i)
            $title = "$($entry.Title)"
            if ([int]$entry.Operation -ne 1 -or [int]$entry.ResultCode -ne 2 -or $title -notmatch '\bKB(\d{5,8})\b') { continue }
            $kb = 'KB' + $Matches[1]
            if ($notCounted -contains $kb) { continue }
            $found += [pscustomobject]@{
                When   = [DateTime]::SpecifyKind($entry.Date, [DateTimeKind]::Utc).ToLocalTime()
                Day    = $false
                Kb     = $kb
                Title  = $title
                Source = 'update history'
            }
        }
    }
} catch {
    $notes += 'The Windows Update history could not be read ({0}); the list of hotfixes was used alone.' -f (Get-ErrorCode $_)
}

# The list of hotfixes: what Windows' own servicing installed, each with the day, which Windows writes as M/d/yyyy.
try {
    foreach ($fix in @(Get-CimInstance -ClassName Win32_QuickFixEngineering)) {
        $day = [datetime]::MinValue
        $formats = [string[]]@('M/d/yyyy', 'yyyyMMdd', 'yyyy-MM-dd')
        $written = "$($fix.CimInstanceProperties['InstalledOn'].Value)".Trim()
        if (-not [datetime]::TryParseExact($written, $formats, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$day)) { continue }
        $found += [pscustomobject]@{ When = $day; Day = $true; Kb = "$($fix.HotFixID)"; Title = "$($fix.Description)"; Source = 'list of hotfixes' }
    }
} catch {
    $notes += 'The list of hotfixes could not be read ({0}); the Windows Update history was used alone.' -f (Get-ErrorCode $_)
}

$now = Get-Date
# One row for each update: an update that needed a restart is in both places, in the list of hotfixes with the
# day it was finished. The newest date counts, and the history's title says more.
$updates = @()
$seen = @{}
foreach ($item in ($found | Sort-Object -Property When -Descending)) {
    if ($seen.ContainsKey($item.Kb)) {
        $known = $seen[$item.Kb]
        if ($item.Source -eq 'update history') { $known.Title = $item.Title }
        if ($known.Source -ne $item.Source) { $known.Source = 'both' }
        continue
    }
    $seen[$item.Kb] = $item
    $updates += $item
}
$found = $updates
$version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$limit = if ($MaxDays -eq 1) { '1 day' } else { '{0} days' -f $MaxDays }
$span = if ($MaxDays -eq 1) { 'day' } else { $limit }

Write-Output '== Windows updates, newest first =='
Write-Pair 'Windows build' ('{0}.{1}' -f $version.CurrentBuildNumber, $version.UBR)
Write-Pair 'Limit' $limit
Write-Output ''
if ($found.Count -gt 0) {
    Write-Table ($found | Select-Object -First 8 | ForEach-Object {
            $title = ConvertTo-Ascii $_.Title
            if ($title.Length -gt 100) { $title = $title.Substring(0, 100) + ' ...' }
            [pscustomobject]@{
                Installed  = if ($_.Day) { $_.When.ToString('yyyy-MM-dd') } else { $_.When.ToString('yyyy-MM-dd HH:mm') }
                KB         = $_.Kb
                'Found in' = $_.Source
                Title      = $title
            }
        })
    Write-Output ''
}
$notes | ForEach-Object { Write-Output $_ }
if ($notes.Count -gt 0) { Write-Output '' }

if ($found.Count -eq 0) {
    Write-Output 'Result: no installed Windows update is known to this computer, in the update history or in the list of hotfixes.'
    exit 1
}
$last = $found[0]
# Whole days; a hotfix has only its day, and counts from that day's start.
$age = [math]::Max(0, [math]::Floor(($now - $last.When).TotalDays))
$ago = if ($age -eq 0) { 'less than a day ago' } elseif ($age -eq 1) { '1 day ago' } else { '{0} days ago' -f $age }
$when = if ($last.Day) { $last.When.ToString('yyyy-MM-dd') } else { $last.When.ToString('yyyy-MM-dd HH:mm') }
if (($now - $last.When).TotalDays -gt $MaxDays) {
    Write-Output ('Result: no Windows update was installed in the last {0}; the last one was {1} on {2}, {3}.' -f $span, $last.Kb, $when, $ago)
    exit 1
}
Write-Output ('Result: the last Windows update was installed on {0} ({1}), {2}; the limit is {3}.' -f $when, $last.Kb, $ago, $limit)
exit 0
