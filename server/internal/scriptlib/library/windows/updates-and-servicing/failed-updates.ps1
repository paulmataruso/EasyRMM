<#
.SYNOPSIS
Lists the updates whose installation failed in the last days, with the error code, and fails when one has not been installed since.

.DESCRIPTION
EasyRMM built-in script win.updates.failed-updates. Read-only.
Reads the Windows Update agent's history. An update that failed counts as settled when the same update, or a newer
one of the same series (next month's cumulative update, a newer definition), was installed afterwards, or when
the list of hotfixes has it. Store apps are left out.
Exit code 0: nothing failed, or all that failed was installed later. Exit code 1: an update failed and has not
been installed since, or the history cannot be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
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

# What a title has in common with next month's or the next version's: the title without its month (2026-11), its
# KB number and its version numbers. Titles are compared with each other, in whatever language they are.
function Get-SeriesKey {
    param([string]$Title)
    $key = $Title -replace '\bKB\d+\b', ' ' -replace '\b\d{4}-\d{2}\b', ' ' -replace '\d+(\.\d+)+', ' ' -replace '[\s(),:-]+', ' '
    $key.Trim().ToLowerInvariant()
}

# The Windows Update agent's history, newest first: installations only (operation 1). It keeps its dates in UTC.
$store = '855e8a7c-ecb4-4ca3-b045-1dfa50104289'
$history = @()
try {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $total = $searcher.GetTotalHistoryCount()
    if ($total -gt 0) {
        $entries = $searcher.QueryHistory(0, [math]::Min($total, 5000))
        $history = @(for ($i = 0; $i -lt $entries.Count; $i++) {
                $entry = $entries.Item($i)
                $title = "$($entry.Title)"
                if (-not $title -or [int]$entry.Operation -ne 1) { continue }
                if ("$($entry.ServiceID)" -eq $store -or $title -match '^9[A-Z0-9]{11}-') { continue }
                [pscustomobject]@{
                    When     = [DateTime]::SpecifyKind($entry.Date, [DateTimeKind]::Utc).ToLocalTime()
                    Title    = $title
                    Kb       = if ($title -match '\bKB(\d{5,8})\b') { 'KB' + $Matches[1] } else { '' }
                    Result   = [int]$entry.ResultCode
                    Code     = [int]$entry.HResult
                    Unmapped = [int]$entry.UnmappedResultCode
                    Id       = "$($entry.UpdateIdentity.UpdateID)"
                }
            })
    }
} catch {
    Write-Output ('Result: the Windows Update history could not be read ({0}), so it is not known whether updates failed.' -f (Get-ErrorCode $_))
    exit 1
}

# The list of hotfixes, for an update that was installed without Windows Update's history knowing: KB and day.
$hotfixDays = @{}
try {
    foreach ($fix in @(Get-CimInstance -ClassName Win32_QuickFixEngineering)) {
        $day = [datetime]::MinValue
        $formats = [string[]]@('M/d/yyyy', 'yyyyMMdd', 'yyyy-MM-dd')
        $written = "$($fix.CimInstanceProperties['InstalledOn'].Value)".Trim()
        if ([datetime]::TryParseExact($written, $formats, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$day)) { $hotfixDays["$($fix.HotFixID)"] = $day }
    }
} catch {
    $hotfixDays = @{}
}

$since = (Get-Date).AddDays(-$Days)
# Result 4 is a failure, 2 a success.
$failures = @($history | Where-Object { $_.Result -eq 4 -and $_.When -ge $since })
$successes = @($history | Where-Object { $_.Result -eq 2 })

$rows = @($failures | Group-Object -Property { if ($_.Id) { $_.Id } else { $_.Title } } | ForEach-Object {
        $last = $_.Group[0]
        $later = @($successes | Where-Object { $_.When -gt $last.When } | Sort-Object -Property When)
        $same = @($later | Where-Object { ($last.Id -and $_.Id -eq $last.Id) -or ($last.Kb -and $_.Kb -eq $last.Kb) })
        $series = Get-SeriesKey $last.Title
        $newer = @($later | Where-Object { $series.Length -ge 12 -and (Get-SeriesKey $_.Title) -eq $series })
        if ($same.Count -gt 0) {
            $settled = 'installed {0}' -f $same[0].When.ToString('yyyy-MM-dd')
        } elseif ($last.Kb -and $hotfixDays.ContainsKey($last.Kb) -and $hotfixDays[$last.Kb] -ge $last.When.Date) {
            $settled = 'installed {0}, by the list of hotfixes' -f $hotfixDays[$last.Kb].ToString('yyyy-MM-dd')
        } elseif ($newer.Count -gt 0) {
            $settled = 'a newer one installed {0}{1}' -f $newer[0].When.ToString('yyyy-MM-dd'), $(if ($newer[0].Kb) { ' ({0})' -f $newer[0].Kb } else { '' })
        } else {
            $settled = 'NOT installed'
        }
        $code = '0x{0:X8}' -f $last.Code
        if ($last.Unmapped -ne 0 -and $last.Unmapped -ne $last.Code) { $code += ' (0x{0:X8})' -f $last.Unmapped }
        $title = ConvertTo-Ascii $last.Title
        if ($title.Length -gt 100) { $title = $title.Substring(0, 100) + ' ...' }
        [pscustomobject]@{
            'Last failed' = $last.When.ToString('yyyy-MM-dd HH:mm')
            Times         = $_.Count
            Error         = $code
            KB            = $last.Kb
            'Since then'  = $settled
            Title         = $title
        }
    } | Sort-Object -Property 'Last failed' -Descending)

$span = if ($Days -eq 1) { 'day' } else { '{0} days' -f $Days }
Write-Output ('== Updates that failed to install in the last {0} ==' -f $span)
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First 100)
    if ($rows.Count -gt 100) { Write-Output ('... and {0} more.' -f ($rows.Count - 100)) }
}
Write-Output ''

$open = @($rows | Where-Object { $_.'Since then' -eq 'NOT installed' })
if ($open.Count -gt 0) {
    $names = @($open | Select-Object -First 5 | ForEach-Object { '{0} ({1})' -f $(if ($_.KB) { $_.KB } else { $_.Title }), $_.Error })
    $more = if ($open.Count -gt 5) { ' and {0} more' -f ($open.Count - 5) } else { '' }
    Write-Output ('Result: updates that failed in the last {0} and have not been installed since: {1}: {2}{3}.' -f $span, $open.Count, ($names -join ', '), $more)
    exit 1
}
if ($rows.Count -gt 0) {
    Write-Output ('Result: updates that failed in the last {0}: {1}; each was installed later, or a newer one of its kind was.' -f $span, $rows.Count)
    exit 0
}
Write-Output ('Result: no update failed to install in the last {0}.' -f $span)
exit 0
