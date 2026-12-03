<#
.SYNOPSIS
Lists the updates that were installed, removed or failed in the last days, from Windows Update's history and the list of hotfixes.

.DESCRIPTION
EasyRMM built-in script win.updates.installed-updates. Read-only.
Reads the Windows Update agent's history (date, title, KB number, result) and adds from the list of hotfixes what
the history does not have, as after the history was reset. Newest first, at most 200 rows. Microsoft Defender's
definition updates and Store apps are counted, not listed: there are several a day.
Exit code 0 always, unless neither the history nor the list of hotfixes can be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 3650)]
    [int]$Days = 90
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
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

# The Windows Update agent's history, newest first. It keeps its dates in UTC.
function Get-UpdateHistory {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $total = $searcher.GetTotalHistoryCount()
    if ($total -lt 1) { return }
    $entries = $searcher.QueryHistory(0, [math]::Min($total, 5000))
    for ($i = 0; $i -lt $entries.Count; $i++) {
        $entry = $entries.Item($i)
        $title = "$($entry.Title)"
        if (-not $title) { continue }
        [pscustomobject]@{
            When      = [DateTime]::SpecifyKind($entry.Date, [DateTimeKind]::Utc).ToLocalTime()
            Title     = $title
            Kb        = if ($title -match '\bKB(\d{5,8})\b') { 'KB' + $Matches[1] } else { '' }
            Operation = [int]$entry.Operation
            Result    = [int]$entry.ResultCode
            Code      = [int]$entry.HResult
            Service   = "$($entry.ServiceID)"
        }
    }
}

# The list of hotfixes: what Windows' own servicing has installed. The date is a day, which Windows writes as
# M/d/yyyy; it is read as written, since PowerShell's own reading of it fails on an empty one.
function Get-InstalledHotfix {
    foreach ($fix in @(Get-CimInstance -ClassName Win32_QuickFixEngineering)) {
        $day = [datetime]::MinValue
        $formats = [string[]]@('M/d/yyyy', 'yyyyMMdd', 'yyyy-MM-dd')
        $written = "$($fix.CimInstanceProperties['InstalledOn'].Value)".Trim()
        $known = [datetime]::TryParseExact($written, $formats, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$day)
        [pscustomobject]@{ Kb = "$($fix.HotFixID)"; Kind = "$($fix.Description)"; When = if ($known) { $day } else { $null } }
    }
}

# Definition updates of Microsoft Defender and its forerunners, by their KB numbers; Store apps by the service
# they come from or by the product number their title starts with.
$definitions = 'KB2267602', 'KB915597', 'KB2461484', 'KB2310138'
$store = '855e8a7c-ecb4-4ca3-b045-1dfa50104289'

$since = (Get-Date).AddDays(-$Days)
$history = @()
$historyError = ''
try { $history = @(Get-UpdateHistory) } catch { $historyError = Get-ErrorCode $_ }
$hotfixes = @()
$hotfixError = ''
try { $hotfixes = @(Get-InstalledHotfix) } catch { $hotfixError = Get-ErrorCode $_ }
if ($historyError -and $hotfixError) {
    Write-Output ('Result: neither the update history ({0}) nor the list of hotfixes ({1}) could be read.' -f $historyError, $hotfixError)
    exit 1
}

$recent = @($history | Where-Object { $_.When -ge $since })
$definitionRows = @($recent | Where-Object { $definitions -contains $_.Kb })
$storeRows = @($recent | Where-Object { $_.Service -eq $store -or $_.Title -match '^9[A-Z0-9]{11}-' })
$listed = @($recent | Where-Object { $definitions -notcontains $_.Kb -and $_.Service -ne $store -and $_.Title -notmatch '^9[A-Z0-9]{11}-' })

$rows = @(foreach ($entry in $listed) {
        # Operation 1 is an installation, 2 a removal; result 2 is success, 3 success with errors, 4 failure, 5 aborted.
        $removal = $entry.Operation -eq 2
        $what = if ($removal) { 'removal' } else { 'installation' }
        $result = switch ($entry.Result) {
            2 { if ($removal) { 'removed' } else { 'installed' } }
            3 { if ($removal) { 'removed, with errors' } else { 'installed, with errors' } }
            4 { '{0} FAILED (0x{1:X8})' -f $what, $entry.Code }
            5 { '{0} aborted' -f $what }
            1 { '{0} in progress' -f $what }
            default { '{0} not started' -f $what }
        }
        $title = ConvertTo-Ascii $entry.Title
        if ($title.Length -gt 110) { $title = $title.Substring(0, 110) + ' ...' }
        [pscustomobject]@{ Sort = $entry.When; Date = $entry.When.ToString('yyyy-MM-dd HH:mm'); KB = $entry.Kb; Result = $result; Title = $title }
    })

# What the history does not show as installed, the list of hotfixes may.
$installed = @($listed | Where-Object { $_.Operation -eq 1 -and ($_.Result -eq 2 -or $_.Result -eq 3) -and $_.Kb } | ForEach-Object { $_.Kb })
$undated = 0
foreach ($fix in $hotfixes) {
    if ($null -eq $fix.When) { $undated++; continue }
    if ($fix.When -lt $since.Date -or $installed -contains $fix.Kb) { continue }
    $kind = ConvertTo-Ascii $fix.Kind
    $rows += [pscustomobject]@{ Sort = $fix.When; Date = $fix.When.ToString('yyyy-MM-dd'); KB = $fix.Kb; Result = 'installed'; Title = ('{0} (from the list of hotfixes; the history does not have it)' -f $kind).TrimStart() }
}
$rows = @($rows | Sort-Object -Property Sort -Descending)

$span = if ($Days -eq 1) { 'day' } else { '{0} days' -f $Days }
Write-Output ('== Updates of the last {0}, newest first ==' -f $span)
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First 200 -Property Date, KB, Result, Title)
    if ($rows.Count -gt 200) { Write-Output ('... and {0} older ones.' -f ($rows.Count - 200)) }
}
Write-Output ''

Write-Output '== Counted, not listed =='
$lastDefinition = if ($definitionRows.Count -gt 0) { ', the last on {0}' -f $definitionRows[0].When.ToString('yyyy-MM-dd HH:mm') } else { '' }
Write-Output ('Microsoft Defender definition updates: {0}{1}' -f $definitionRows.Count, $lastDefinition)
Write-Output ('Store apps: {0}' -f $storeRows.Count)
if ($undated -gt 0) { Write-Output ('Hotfixes without a date of installation: {0}' -f $undated) }
if ($historyError) { Write-Output ('The Windows Update history could not be read ({0}): only the list of hotfixes is shown.' -f $historyError) }
if ($hotfixError) { Write-Output ('The list of hotfixes could not be read ({0}): only the Windows Update history is shown.' -f $hotfixError) }
Write-Output ''

$failed = @($rows | Where-Object { $_.Result -like '*FAILED*' }).Count
$good = @($rows | Where-Object { $_.Result -like 'installed*' }).Count
Write-Output ('Result: in the last {0}, updates installed: {1}; failed attempts: {2}; other entries: {3}. Defender definition updates, not listed: {4}.' -f $span, $good, $failed, ($rows.Count - $good - $failed), $definitionRows.Count)
exit 0
