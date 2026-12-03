<#
.SYNOPSIS
Shows when Windows last really started and how long it has been up, and fails when that is longer than the limit.

.DESCRIPTION
EasyRMM built-in script win.system.uptime-check. Read-only.
With fast startup on, shutting down and switching on again does not start Windows afresh: the kernel is resumed from
disk. The script reads from the System log how each start was made, and counts from the last full start.
Exit code 0: Windows has been up for no longer than the limit. Exit code 1: it has been up for longer.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 3650)]
    [int]$MaxDays = 30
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

function Format-Span {
    param([timespan]$Span)
    '{0} days {1} hours {2} minutes' -f $Span.Days, $Span.Hours, $Span.Minutes
}

$kinds = @{ 0 = 'full start'; 1 = 'fast startup (resumed, not started afresh)'; 2 = 'resumed from hibernation' }

$now = Get-Date
$reported = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime

# Every time the computer is switched on, the boot loader writes event 27 with how Windows came up:
# 0 a full start, 1 fast startup (the kernel is read back from the hibernation file), 2 back from hibernation.
$starts = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Boot'; Id = 27 } -MaxEvents 1000 -ErrorAction SilentlyContinue |
        ForEach-Object { [pscustomobject]@{ When = $_.TimeCreated; Kind = [int]$_.Properties[0].Value } })

# The start that counts is the last full one. The newest event is that of the running Windows: the log loses its
# oldest events first, so when that one is gone (the log was emptied since), none is left.
$since = $reported
$how = 'how is not recorded: the System log was emptied since'
$orEarlier = $false
$poweredOn = $null
if ($starts.Count -gt 0) {
    $how = $kinds[0]
    if ($starts[0].Kind -ne 0) {
        $poweredOn = $starts[0]
        $full = @($starts | Where-Object { $_.Kind -eq 0 })
        if ($full.Count -gt 0) {
            if ($full[0].When -lt $since) { $since = $full[0].When }
        } else {
            # No full start is left in the log: Windows started before the oldest event in it.
            if ($starts[-1].When -lt $since) { $since = $starts[-1].When }
            $how = 'the full start is older than the System log'
            $orEarlier = $true
        }
    }
}
$up = $now - $since

# Fast startup needs its switch (or the policy that requires it) and a hibernation file.
$switch = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -ErrorAction SilentlyContinue).HiberbootEnabled
$policy = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -ErrorAction SilentlyContinue).HiberbootEnabled
$hibernationFile = [System.IO.File]::Exists((Join-Path $env:SystemDrive 'hiberfil.sys'))
$fastStartupOn = $false
if ($policy -eq 1 -or $switch -eq 1) {
    if ($hibernationFile) {
        $fastStartupOn = $true
        $fastStartup = if ($policy -eq 1) { 'on (required by policy)' } else { 'on' }
    } else {
        $fastStartup = 'switched on, but without effect: this computer has no hibernation file'
    }
} else {
    $fastStartup = 'off'
}

Write-Output '== Uptime =='
Write-Pair 'Windows started' ('{0}{1} ({2})' -f $since.ToString('yyyy-MM-dd HH:mm'), $(if ($orEarlier) { ' or earlier' } else { '' }), $how)
Write-Pair 'Up for' ($(if ($orEarlier) { 'at least ' } else { '' }) + (Format-Span $up))
$limit = if ($MaxDays -eq 1) { '1 day' } else { '{0} days' -f $MaxDays }
Write-Pair 'Limit' $limit
if ($poweredOn) {
    $kind = if ($kinds.ContainsKey($poweredOn.Kind)) { $kinds[$poweredOn.Kind] } else { 'kind {0}' -f $poweredOn.Kind }
    Write-Pair 'Last switched on' ('{0}, {1}' -f $poweredOn.When.ToString('yyyy-MM-dd HH:mm'), $kind)
}
Write-Pair 'Fast startup' $fastStartup
if ($fastStartupOn) {
    Write-Output 'With fast startup on, only Restart starts Windows afresh; shutting down and switching on again does not.'
}
Write-Output ''

if ($starts.Count -gt 0) {
    Write-Output '== How the computer came up, newest first =='
    Write-Table ($starts | Select-Object -First 10 | ForEach-Object {
            [pscustomobject]@{ When = $_.When.ToString('yyyy-MM-dd HH:mm'); How = if ($kinds.ContainsKey($_.Kind)) { $kinds[$_.Kind] } else { 'kind {0}' -f $_.Kind } }
        })
    Write-Output ''
}

$length = '{0} days {1} hours' -f $up.Days, $up.Hours
$from = $since.ToString('yyyy-MM-dd HH:mm')
if ($orEarlier) {
    $length = 'at least ' + $length
    $from += ' or earlier'
}
if ($up.TotalDays -gt $MaxDays) {
    $advice = if ($fastStartupOn) { ' Restart it: with fast startup on, shutting down does not start Windows afresh.' } else { '' }
    Write-Output ('Result: Windows has been up for {0}, since {1}: longer than the limit of {2}.{3}' -f $length, $from, $limit, $advice)
    exit 1
}
Write-Output ('Result: Windows has been up for {0}, since {1}; the limit is {2}.' -f $length, $from, $limit)
exit 0
