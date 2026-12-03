<#
.SYNOPSIS
Sets the computer's time zone, and shows the zone and the local time before and after.

.DESCRIPTION
EasyRMM built-in script win.system.set-time-zone. Changes the computer: its time zone. The clock itself (the
moment in time) is not touched, and no restart is needed. With -WhatIf it only says what it would do.
When the ID is not one Windows knows, the IDs and names that contain the text are listed, and nothing is changed.
Exit code 0: the time zone was set (or would be), or was that already. Exit code 1: the ID is not known, or
Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TimeZoneId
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

function Format-Offset {
    param([timespan]$Offset)
    $sign = if ($Offset -lt [timespan]::Zero) { '-' } else { '+' }
    'UTC{0}{1:00}:{2:00}' -f $sign, [math]::Abs($Offset.Hours), [math]::Abs($Offset.Minutes)
}

function Format-Zone {
    param([TimeZoneInfo]$Zone)
    # The offset that holds right now, daylight saving time included.
    $utc = [DateTime]::UtcNow
    '{0} ({1}), local time {2}' -f $Zone.Id, (Format-Offset $Zone.GetUtcOffset($utc)), [TimeZoneInfo]::ConvertTimeFromUtc($utc, $Zone).ToString('yyyy-MM-dd HH:mm')
}

function Exit-Unchanged {
    param([string]$Why)
    Write-Output ('Result: nothing was changed: {0}' -f $Why)
    exit 1
}

$wanted = "$TimeZoneId".Trim()
if (-not $wanted) { Exit-Unchanged 'no time zone was given (-TimeZoneId), for example UTC or Eastern Standard Time.' }
if ($wanted.Length -gt 64 -or $wanted -notmatch '^[A-Za-z0-9 .,:&()+_-]+$') {
    Exit-Unchanged 'a time zone ID, or the part of a name to look for, is at most 64 letters, digits, spaces and the signs . , : & ( ) + - _'
}

$zones = @([TimeZoneInfo]::GetSystemTimeZones())
$zone = $zones | Where-Object { $_.Id -eq $wanted } | Select-Object -First 1
if ($null -eq $zone) {
    # Not an ID: help with the IDs and names that contain the text.
    $near = @($zones | Where-Object {
            $_.Id.IndexOf($wanted, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $_.DisplayName.IndexOf($wanted, [StringComparison]::OrdinalIgnoreCase) -ge 0
        })
    if ($near.Count -eq 0) {
        Exit-Unchanged ('"{0}" is not a time zone ID of this Windows, and no ID or name contains it. Try a part of the name, such as Pacific or Europe.' -f $wanted)
    }
    Write-Output ('== Time zones that contain "{0}" ==' -f $wanted)
    Write-Table ($near | Select-Object -First 50 | ForEach-Object { [pscustomobject]@{ ID = $_.Id; Name = ConvertTo-Ascii $_.DisplayName } })
    if ($near.Count -gt 50) { Write-Output ('... and {0} more.' -f ($near.Count - 50)) }
    Write-Output ''
    Exit-Unchanged ('"{0}" is not a time zone ID. Give one of the {1} IDs above, whole.' -f $wanted, $near.Count)
}

[TimeZoneInfo]::ClearCachedData()
$before = [TimeZoneInfo]::Local
Write-Pair 'Time zone now' (Format-Zone $before)
Write-Pair 'Asked for' (Format-Zone $zone)
Write-Output ''

if ($before.Id -eq $zone.Id) {
    Write-Output ('Result: nothing was changed: the time zone is {0} already.' -f $zone.Id)
    exit 0
}

if ($PSCmdlet.ShouldProcess('the time zone', ('set to {0}' -f $zone.Id))) {
    try {
        Set-TimeZone -Id $zone.Id
    } catch {
        Exit-Unchanged ('Windows refused: {0}' -f (ConvertTo-Ascii "$($_.Exception.Message)"))
    }
    [TimeZoneInfo]::ClearCachedData()
    $after = [TimeZoneInfo]::Local
    Write-Pair 'Time zone after' (Format-Zone $after)
    Write-Output ''
    if ($after.Id -ne $zone.Id) {
        Write-Output ('Result: Windows took the change without an error, but the time zone is {0}, not {1}.' -f $after.Id, $zone.Id)
        exit 1
    }
    Write-Output ('Result: the time zone was changed from {0} to {1}.' -f $before.Id, $after.Id)
} else {
    Write-Output ('Result: nothing was changed (dry run): the time zone would be changed from {0} to {1}.' -f $before.Id, $zone.Id)
}
exit 0
