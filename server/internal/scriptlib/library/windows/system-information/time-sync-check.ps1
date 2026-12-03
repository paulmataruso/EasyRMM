<#
.SYNOPSIS
Shows how this computer keeps its clock right and how far the clock is off its time source, and fails when it is off.

.DESCRIPTION
EasyRMM built-in script win.system.time-sync-check. Read-only.
Shows the Windows Time service, its source and when the clock was last synchronized, then asks the source for the
time and compares. A computer that is not in a domain starts the service only when a synchronization is due, so
there a stopped service is normal; on a domain member it must run.
Exit code 0: the clock is within the limit of its source. Exit code 1: the clock is off by more than the limit, it
is synchronized with no source and none that is set answers, the service is disabled, or it is not running on a
domain member.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 3600)]
    [int]$MaxOffsetSeconds = 60
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-20} {1}' -f ($Name + ':'), $Value)
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function ConvertTo-Number {
    param([string]$Text)
    [double]::Parse(($Text -replace ',', '.'), [cultureinfo]::InvariantCulture)
}

function Format-Age {
    param([timespan]$Span)
    if ($Span.TotalMinutes -lt 2) { return 'just now' }
    if ($Span.TotalHours -lt 2) { return '{0} minutes ago' -f [math]::Round($Span.TotalMinutes) }
    if ($Span.TotalDays -lt 2) { return '{0} hours ago' -f [math]::Round($Span.TotalHours) }
    '{0} days ago' -f [math]::Round($Span.TotalDays)
}

function Format-Seconds {
    param([double]$Seconds)
    $size = [math]::Abs($Seconds)
    if ($size -lt 10) { return [math]::Round($size, 2).ToString('0.00', [cultureinfo]::InvariantCulture) }
    [math]::Round($size).ToString([cultureinfo]::InvariantCulture)
}

$w32tm = Join-Path $env:SystemRoot 'System32\w32tm.exe'
$now = Get-Date
$problems = @()

# The service.
$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'W32Time'"
if ($null -eq $service) {
    Write-Output 'Result: this computer has no Windows Time service.'
    exit 1
}
$computer = Get-CimInstance -ClassName Win32_ComputerSystem
$inDomain = [bool]$computer.PartOfDomain
$running = $service.State -eq 'Running'
$onTrigger = Test-Path -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\TriggerInfo'
$startup = switch ($service.StartMode) {
    'Auto' { 'started with Windows' }
    'Manual' { if ($onTrigger) { 'started by a trigger when needed' } else { 'started by hand' } }
    'Disabled' { 'disabled' }
    default { 'start type ' + "$($service.StartMode)".ToLowerInvariant() }
}
if ($service.StartMode -eq 'Disabled') {
    $problems += 'the Windows Time service is disabled'
} elseif (-not $running -and $inDomain) {
    $problems += 'the Windows Time service is not running, which a domain member needs'
}

# What it is set to synchronize with: policy first, then the service's own settings.
$type = $null
$servers = $null
foreach ($path in 'HKLM:\SOFTWARE\Policies\Microsoft\W32Time\Parameters', 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters') {
    $settings = Get-ItemProperty -LiteralPath $path -ErrorAction SilentlyContinue
    if ($null -eq $settings) { continue }
    if (-not $type -and $settings.Type) { $type = "$($settings.Type)" }
    if (-not $servers -and $settings.NtpServer) { $servers = "$($settings.NtpServer)".Trim() }
}
$configured = switch ($type) {
    'NTP' { if ($servers) { $servers } else { 'no server is set' } }
    'NT5DS' { 'the domain''s time hierarchy' }
    'AllSync' { if ($servers) { 'the domain''s time hierarchy, and ' + $servers } else { 'the domain''s time hierarchy' } }
    'NoSync' { 'none: synchronization is switched off' }
    default { 'not set' }
}

# What the running service says. w32tm prints its labels in the computer's language, but always the same lines
# in the same order, so the values are taken by position and only their numbers are read.
$synchronized = $false
$source = $null
$sinceSync = $null
$ownOffset = $null
$syncError = $null
$unread = $null
if ($running) {
    $lines = @(Invoke-Native $w32tm @('/query', '/status', '/verbose') | Where-Object { "$_".Trim() })
    if ($script:NativeExit -ne 0) {
        $unread = 'w32tm ended with code 0x{0:X8}' -f $script:NativeExit
    } elseif ($lines.Count -lt 16) {
        $unread = 'w32tm answered with {0} lines where 16 are expected' -f $lines.Count
    } else {
        $values = @($lines | ForEach-Object { ($_ -split ':', 2)[-1].Trim() })
        $leap = if ($values[0] -match '^(\d+)') { [int]$Matches[1] } else { 3 }
        $stratum = if ($values[1] -match '^(\d+)') { [int]$Matches[1] } else { 0 }
        $reference = if ($values[5] -match '0x([0-9A-Fa-f]{8})') { $Matches[1].ToUpperInvariant() } else { '00000000' }
        if ($values[9] -match '^([+-]?\d+[.,]\d+)s') { $ownOffset = ConvertTo-Number $Matches[1] }
        if ($values[14] -match '^(0x[0-9A-Fa-f]+|\d+)') { $syncError = $Matches[1] }
        # 4C4F434C is "LOCL": the service follows the computer's own clock, which is no source.
        if ($leap -ne 3 -and $stratum -gt 0 -and $reference -ne '00000000' -and $reference -ne '4C4F434C') {
            $synchronized = $true
            $source = $values[7]
            if ($values[15] -match '^(\d+[.,]\d+)s') { $sinceSync = [timespan]::FromSeconds((ConvertTo-Number $Matches[1])) }
        } elseif ($reference -eq '4C4F434C') {
            $source = 'the computer''s own clock'
        }
    }
}

# When the service is stopped, or has not synchronized since it started, the System log knows the last time.
$lastSync = $null
$lastSyncNote = ''
if ($synchronized -and $null -ne $sinceSync) {
    $lastSync = $now - $sinceSync
} else {
    # Event 35: the service began to set the clock by a source, which is the event's first value.
    $logged = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Time-Service'; Id = 35 } -MaxEvents 1 -ErrorAction SilentlyContinue
    if ($null -ne $logged) {
        $lastSync = $logged.TimeCreated
        $lastSyncNote = ', by the System log'
        if ($logged.Properties.Count -gt 0) {
            $loggedSource = ("$($logged.Properties[0].Value)" -split ' ')[0] -replace '[^\x20-\x7E]', '?'
            if ($loggedSource) { $lastSyncNote = ' with {0}, by the System log' -f $loggedSource }
        }
    }
}

# Whom to ask for the time: the source in use, or else the servers that are set (a list with spaces between), in
# their order, until one answers. A source with a space in its name is no server on the network: a virtual
# machine's host, for one.
$candidates = @()
if ($synchronized) {
    $candidates = @(("$source" -split ',')[0].Trim())
} elseif (($type -eq 'NTP' -or $type -eq 'AllSync') -and $servers) {
    $candidates = @($servers -split '\s+' | ForEach-Object { ($_ -split ',')[0] })
}
$candidates = @($candidates | Where-Object { $_ -match '^[A-Za-z0-9]([A-Za-z0-9._-]{0,252}[A-Za-z0-9])?$' } | Select-Object -First 3)

$peer = $null
$offset = $null
$measured = ''
$silent = @()
foreach ($candidate in $candidates) {
    # Each sample is a line "09:07:30, +01.0387751s", or the same with an error code in place of the offset.
    $samples = @(Invoke-Native $w32tm @('/stripchart', "/computer:$candidate", '/samples:3', '/dataonly'))
    $code = $script:NativeExit
    $good = @($samples | ForEach-Object { if ($_ -match '([+-]\d+[.,]\d+)s\s*$') { ConvertTo-Number $Matches[1] } })
    if ($good.Count -gt 0) {
        $peer = $candidate
        $offset = $good[-1]
        $measured = 'asked {0} ({1} of 3 answers)' -f $peer, $good.Count
        break
    }
    $why = @($samples | ForEach-Object { if ($_ -match '(0x[0-9A-Fa-f]{8})') { $Matches[1] } } | Select-Object -Last 1)
    if ($why.Count -eq 0 -and $code -ne 0) { $why = @('0x{0:X8}' -f $code) }
    $reason = switch ("$why") {
        '0x800705B4' { 'no answer in time' }
        '0x80072AF9' { 'its name is not known to DNS' }
        '' { 'no answer' }
        default { 'error ' + $why }
    }
    $silent += '{0} ({1})' -f $candidate, $reason
}
if ($null -eq $offset) {
    if ($synchronized -and $null -ne $ownOffset) {
        # The service is synchronized, and its source is no server on the network (a virtual machine's host, for
        # one) or did not answer this script's own question (a firewall may let only the service through): the
        # service's own figure stands.
        $offset = $ownOffset
        $measured = if ($silent.Count -gt 0) { 'the Windows Time service''s own figure (its source did not answer this script)' }
        else { 'the Windows Time service''s own figure (its source cannot be asked over the network)' }
    } elseif ($silent.Count -gt 0) {
        $problems += 'the time source could not be asked: {0}' -f ($silent -join ', ')
    } elseif ($unread) {
        $problems += 'the Windows Time service could not be asked for its source ({0})' -f $unread
    } else {
        $problems += 'the clock is not synchronized with any time source'
    }
}

Write-Output '== Windows Time service =='
Write-Pair 'Service' ('{0}; {1}' -f "$($service.State)".ToLowerInvariant(), $startup)
Write-Pair 'Member of' $(if ($inDomain) { 'domain ' + $computer.Domain } else { 'no domain' })
Write-Pair 'Set to follow' $configured
if ($running) {
    $state = if ($unread) { 'not understood: ' + $unread }
    elseif ($synchronized) { 'synchronized with ' + $source }
    elseif ($source) { 'follows ' + $source }
    else { 'has not synchronized since it started' }
    if ($syncError -and $syncError -ne '0') { $state += ' (last error code {0})' -f $syncError }
    Write-Pair 'Service says' $state
}
if ($null -ne $lastSync) {
    Write-Pair 'Last synchronized' ('{0} ({1}){2}' -f $lastSync.ToString('yyyy-MM-dd HH:mm'), (Format-Age ($now - $lastSync)), $lastSyncNote)
} else {
    Write-Pair 'Last synchronized' 'the System log has no record of it'
}
Write-Output ''

Write-Output '== Clock =='
$limit = if ($MaxOffsetSeconds -eq 1) { '1 second' } else { '{0} seconds' -f $MaxOffsetSeconds }
$against = if ($peer) { $peer } else { 'its time source' }
if ($null -ne $offset) {
    # A positive offset is what must be added to this computer's clock: the clock is behind.
    $off = if ([math]::Abs($offset) -lt 0.005) { 'less than 0.01 seconds off' }
    elseif ($offset -gt 0) { '{0} seconds behind' -f (Format-Seconds $offset) }
    else { '{0} seconds ahead of' -f (Format-Seconds $offset) }
    Write-Pair 'Offset' ('{0} the source' -f $off)
    Write-Pair 'Measured' $measured
    if ($silent.Count -gt 0) { Write-Pair 'Did not answer' ($silent -join ', ') }
    if ([math]::Abs($offset) -gt $MaxOffsetSeconds) {
        $problems += 'the clock is {0} {1}, more than the limit of {2}' -f $off, $against, $limit
    }
} else {
    Write-Pair 'Offset' 'not measured'
    if ($silent.Count -gt 0) { Write-Pair 'Did not answer' ($silent -join ', ') }
}
Write-Pair 'Limit' $limit
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: {0}.' -f ($problems -join '; '))
    exit 1
}
Write-Output ('Result: the clock is {0} {1}, within the limit of {2}.' -f $off, $against, $limit)
exit 0
