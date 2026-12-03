<#
.SYNOPSIS
Searches the computer's own update source for updates that are not installed yet, and lists them; it installs nothing.

.DESCRIPTION
EasyRMM built-in script win.updates.pending-updates. Read-only.
Asks the Windows Update agent to search its source (Windows Update, or the WSUS server that policy names) for
software updates that are neither installed nor hidden, and lists KB number, severity, how much the download can
come to, whether the update is downloaded already, whether it needs a restart, and the title. It only searches:
nothing is downloaded, installed or hidden. A search can take several minutes.
Exit code 0: the search was done, whatever it found. Exit code 1: the search could not be done.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

# What the commonest failures of a search mean, by their code.
$reasons = @{
    '0x8024402C' = 'the name of the update server could not be looked up (DNS, or a proxy that is not set)'
    '0x80072EE7' = 'the name of the update server could not be looked up (DNS)'
    '0x80072EE2' = 'the update server did not answer in time'
    '0x80072EFD' = 'no connection to the update server could be made'
    '0x80072F8F' = 'the secure connection to the update server failed: check the computer''s date, time and certificates'
    '0x80244022' = 'the update server is not available at the moment (HTTP 503)'
    '0x80244019' = 'the update server answered "not found" (HTTP 404): the WSUS address may be wrong'
    '0x80244010' = 'the update server needed too many round trips; a second search usually gets through'
    '0x80240438' = 'the update server cannot be reached from this computer'
    '0x8024500C' = 'policy forbids this computer to go to Microsoft''s update servers'
    '0x8024002E' = 'access to Windows Update is switched off by policy'
    '0x80070422' = 'the Windows Update service is disabled'
    '0x8024001E' = 'the Windows Update service was stopped while it searched'
}

# Whom the update agent asks: the WSUS server that policy names, or else its default service.
$policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' -ErrorAction SilentlyContinue
$policyAu = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -ErrorAction SilentlyContinue
$source = 'Windows Update'
if ($null -ne $policyAu -and $policyAu.UseWUServer -eq 1 -and $null -ne $policy -and $policy.WUServer) {
    $source = 'the WSUS server {0}' -f (ConvertTo-Ascii "$($policy.WUServer)")
}

$started = Get-Date
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'EasyRMM script library'
    if ($source -eq 'Windows Update') {
        foreach ($service in (New-Object -ComObject Microsoft.Update.ServiceManager).Services) {
            if ($service.IsDefaultAUService) { $source = ConvertTo-Ascii "$($service.Name)" }
        }
    }
    $searcher = $session.CreateUpdateSearcher()
    # Software only (no drivers), not installed, not hidden by an administrator.
    $answer = $searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
} catch {
    $exception = $_.Exception
    while ($null -ne $exception.InnerException) { $exception = $exception.InnerException }
    $code = '0x{0:X8}' -f $exception.HResult
    $reason = if ($reasons.ContainsKey($code)) { $reasons[$code] } else { (ConvertTo-Ascii "$($exception.Message)").Trim() }
    Write-Output ('Result: the search for updates could not be done, asking {0}: {1} (error {2}).' -f $source, $reason, $code)
    exit 1
}
$seconds = [math]::Round(((Get-Date) - $started).TotalSeconds)

$rank = @{ 'Critical' = 0; 'Important' = 1; 'Moderate' = 2; 'Low' = 3 }
$rows = @(for ($i = 0; $i -lt $answer.Updates.Count; $i++) {
        $update = $answer.Updates.Item($i)
        $title = ConvertTo-Ascii "$($update.Title)"
        $kb = ''
        if ($update.KBArticleIDs.Count -gt 0) { $kb = 'KB' + $update.KBArticleIDs.Item(0) } elseif ($title -match '\bKB(\d{5,8})\b') { $kb = 'KB' + $Matches[1] }
        $severity = "$($update.MsrcSeverity)"
        # The update agent gives the least and the most that may be downloaded. A Windows update of today comes
        # in many parts of which a computer fetches the few it needs, so its "most" runs to many gigabytes.
        $least = [double]$update.MinDownloadSize
        $most = [double]$update.MaxDownloadSize
        # 0: never needs a restart, 1: always, 2: may ask for one.
        $restart = 'not known'
        try {
            $restart = switch ([int]$update.InstallationBehavior.RebootBehavior) { 0 { 'no' } 1 { 'yes' } 2 { 'may be' } default { 'not known' } }
        } catch {
            $restart = 'not known'
        }
        if ($update.BrowseOnly) { $title += ' [optional]' }
        if ($title.Length -gt 110) { $title = $title.Substring(0, 110) + ' ...' }
        [pscustomobject]@{
            Order      = if ($rank.ContainsKey($severity)) { $rank[$severity] } else { 4 }
            KB         = $kb
            Severity   = if ($severity) { $severity } else { '-' }
            'Least MB' = if ($most -gt 0) { [long][math]::Round($least / 1MB) } else { '-' }
            'Most MB'  = if ($most -gt 0) { [long][math]::Max(1, [math]::Round($most / 1MB)) } else { '-' }
            Downloaded = if ($update.IsDownloaded) { 'yes' } else { 'no' }
            Restart    = $restart
            Title      = $title
        }
    })
$rows = @($rows | Sort-Object -Property Order, Title)

Write-Output ('== Updates that are not installed, as {0} answered ==' -f $source)
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First 100 -Property KB, Severity, 'Least MB', 'Most MB', Downloaded, Restart, Title)
    if ($rows.Count -gt 100) { Write-Output ('... and {0} more.' -f ($rows.Count - 100)) }
    Write-Output 'Least and most: what the download can come to. An update in many parts fetches only those this computer needs.'
}
Write-Output ''
Write-Output ('The search took {0} seconds. Drivers and updates that an administrator has hidden are not searched for.' -f $seconds)
# Result 3: the search was done, but the source had errors for some updates.
$incomplete = ''
if ([int]$answer.ResultCode -eq 3 -or $answer.Warnings.Count -gt 0) {
    $codes = @(for ($i = 0; $i -lt $answer.Warnings.Count; $i++) { '0x{0:X8}' -f $answer.Warnings.Item($i).HResult })
    $codes = @($codes | Select-Object -Unique -First 5)
    Write-Output ('The source reported errors for part of the search: {0}. The list may be incomplete.' -f $(if ($codes.Count -gt 0) { $codes -join ', ' } else { 'no code given' }))
    $incomplete = ' The source reported errors, so the list may be incomplete.'
}
Write-Output ''

if ($rows.Count -eq 0) {
    Write-Output ('Result: no update is waiting to be installed; {0} was asked.{1}' -f $source, $incomplete)
    exit 0
}
$grave = @($rows | Where-Object { $_.Order -le 1 }).Count
$here = @($rows | Where-Object { $_.Downloaded -eq 'yes' }).Count
Write-Output ('Result: updates waiting to be installed: {0}, of which critical or important: {1}, downloaded already: {2}; {3} was asked.{4}' -f $rows.Count, $grave, $here, $source, $incomplete)
exit 0
