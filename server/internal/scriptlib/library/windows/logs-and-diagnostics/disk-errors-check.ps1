<#
.SYNOPSIS
Lists the events of the last days that mean trouble with a disk, a storage controller or a file system, and fails when there is one.

.DESCRIPTION
EasyRMM built-in script win.logs.disk-errors-check. Read-only.
Exit code 0: no event that means trouble in the period (early signs alone do not fail the check).
Exit code 1: at least one such event.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 90)]
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'

# The most events read.
$cap = 5000

# The events this check knows, all in the System log. A "problem" fails the check. A "watch" event is listed and
# does not fail it: it is an early sign, or it is also logged when a USB or virtual disk is taken away while in use.
# "(controller)" stands for the driver of a storage controller: storahci, stornvme, a RAID driver and so on.
#
#   Source                  ID   Kind     Meaning
#   disk                     7   problem  bad block
#   disk                    11   problem  controller error
#   disk                    52   problem  the drive predicts its own failure (SMART)
#   disk                   154   problem  an operation failed with a hardware error
#   disk                    51   watch    error during a paging operation
#   disk                   153   watch    an operation was tried again
#   (controller)             9   problem  the device did not answer in time
#   (controller)            11   problem  controller error
#   (controller)           129   problem  the device was reset because it stopped answering
#   Ntfs                    50   problem  delayed write failed: data was lost
#   Ntfs                    55   problem  file system corruption
#   Ntfs                   131   problem  corruption that could not be repaired
#   Ntfs                   130   watch    corruption that was repaired
#   Ntfs                    57   watch    data could not be flushed to the transaction log
#   Microsoft-Windows-Ntfs  98   problem  the volume needs a repair (only when not logged as information)
#   Microsoft-Windows-Ntfs 140   watch    data could not be flushed to the transaction log
#   Microsoft-Windows-ReFS 133   problem  checksum error that could not be corrected
#   volsnap                 14   problem  shadow copies aborted after an input/output failure
#   volsnap         25, 35, 36   watch    shadow copies deleted: their storage could not grow
$known = @(
    @{ Source = 'disk'; Id = 7; Fails = $true; What = 'bad block on the disk' }
    @{ Source = 'disk'; Id = 11; Fails = $true; What = 'controller error' }
    @{ Source = 'disk'; Id = 52; Fails = $true; What = 'the drive predicts its own failure (SMART)' }
    @{ Source = 'disk'; Id = 154; Fails = $true; What = 'an operation failed with a hardware error' }
    @{ Source = 'disk'; Id = 51; Fails = $false; What = 'error during a paging operation' }
    @{ Source = 'disk'; Id = 153; Fails = $false; What = 'an operation was tried again' }
    @{ Source = '(controller)'; Id = 9; Fails = $true; What = 'the device did not answer in time' }
    @{ Source = '(controller)'; Id = 11; Fails = $true; What = 'controller error' }
    @{ Source = '(controller)'; Id = 129; Fails = $true; What = 'the device was reset because it stopped answering' }
    @{ Source = 'Ntfs'; Id = 50; Fails = $true; What = 'delayed write failed: data was lost' }
    @{ Source = 'Ntfs'; Id = 55; Fails = $true; What = 'file system corruption' }
    @{ Source = 'Ntfs'; Id = 131; Fails = $true; What = 'file system corruption that could not be repaired: run chkdsk' }
    @{ Source = 'Ntfs'; Id = 130; Fails = $false; What = 'file system corruption that was repaired' }
    @{ Source = 'Ntfs'; Id = 57; Fails = $false; What = 'data could not be flushed to the transaction log' }
    @{ Source = 'Microsoft-Windows-Ntfs'; Id = 98; Fails = $true; What = 'the volume needs a repair (chkdsk)' }
    @{ Source = 'Microsoft-Windows-Ntfs'; Id = 140; Fails = $false; What = 'data could not be flushed to the transaction log' }
    @{ Source = 'Microsoft-Windows-ReFS'; Id = 133; Fails = $true; What = 'checksum error that could not be corrected' }
    @{ Source = 'volsnap'; Id = 14; Fails = $true; What = 'shadow copies aborted after an input/output failure' }
    @{ Source = 'volsnap'; Id = 25; Fails = $false; What = 'shadow copies deleted: their storage could not grow in time' }
    @{ Source = 'volsnap'; Id = 35; Fails = $false; What = 'shadow copies deleted: their storage could not grow' }
    @{ Source = 'volsnap'; Id = 36; Fails = $false; What = 'shadow copies deleted: their storage reached its limit' }
)

# Drivers of storage controllers that log under their own name: the common ones, and those of this computer's
# controllers. Left out are the drivers for USB disks, which log resets when a disk is unplugged, and those for
# VHD files, Storage Spaces and iSCSI, which are not the controller of a disk in this computer.
$controllers = @('storahci', 'stornvme', 'storvsc', 'vioscsi', 'viostor', 'pvscsi', 'atapi', 'iaStorA', 'iaStorAC', 'iaStorAV', 'iaStorAVC', 'iaStorV', 'iaStorVD',
    'LSI_SAS', 'LSI_SAS2', 'LSI_SAS2i', 'LSI_SAS3', 'LSI_SAS3i', 'megasas', 'megasas2i', 'megasas35i', 'percsas2i', 'percsas3i', 'ItSas35i', 'HpSAMD', 'SmartSAMD',
    'arcsas', 'nvstor', 'amdsata')
$notControllers = @('spaceport', 'vhdmp', 'iScsiPrt', 'UASPStor', 'USBSTOR')
# WMI is asked for two things that only add to what the event log says. On a computer with storage trouble it may
# not answer at all, and a time limit on the question itself does not hold for it, so each answer is waited for on a
# second thread, and only this long. The events are reported all the same.
$wmiSeconds = 20
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question is asked.
    param([string]$Command, [hashtable]$Parameters, [int]$Seconds)
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    $shell.EndInvoke($pending)
    $shell.Dispose()
}

try {
    # The device classes "IDE ATA/ATAPI controllers" and "Storage controllers".
    $filter = "ClassGuid = '{4d36e96a-e325-11ce-bfc1-08002be10318}' OR ClassGuid = '{4d36e97b-e325-11ce-bfc1-08002be10318}'"
    $devices = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_PnPEntity'; Filter = $filter; ErrorAction = 'Stop' } $wmiSeconds)
    if ($script:NoAnswer) { throw ('Windows did not answer in {0} seconds' -f $wmiSeconds) }
    foreach ($device in $devices) {
        if ($device.Service -and $controllers -notcontains $device.Service -and $notControllers -notcontains $device.Service) { $controllers += $device.Service }
    }
} catch {
    $cause = $_.Exception
    while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
    Write-Output ('This computer''s storage controllers could not be listed ({0}); only the common drivers are looked for.' -f ("$($cause.Message)" -replace '\s+', ' ').Trim())
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Read-EventLog {
    # The newest events of a log that match an XPath query, newest first, without formatting their messages.
    # A log that does not exist gives nothing.
    param([string]$LogName, [string]$XPath, [int]$Max)
    $found = New-Object System.Collections.Generic.List[object]
    $query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($LogName, [System.Diagnostics.Eventing.Reader.PathType]::LogName, $XPath)
    $query.ReverseDirection = $true
    try {
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        if ($cause -is [System.Diagnostics.Eventing.Reader.EventLogNotFoundException]) { return $found }
        throw
    }
    try {
        while ($found.Count -lt $Max) {
            $record = $reader.ReadEvent()
            if ($null -eq $record) { break }
            $found.Add($record)
        }
    } finally {
        $reader.Dispose()
    }
    $found
}

function Get-Device {
    # The disk or volume an event is about: a drive letter when the event has one, or else its device or volume name.
    param($Record)
    $values = @($Record.Properties | ForEach-Object { $_.Value } | Where-Object { $_ -is [string] } | ForEach-Object { $_.Trim() })
    foreach ($pattern in '^[A-Za-z]:\\?$', '^\\Device\\\S+$', '^\\\\\?\\Volume\{[0-9A-Fa-f-]+\}\\?$') {
        foreach ($value in $values) {
            if ($value -match $pattern) { return $value }
        }
    }
    ''
}

$since = (Get-Date).AddDays(-$Days)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
# The event log takes about twenty IDs in one query; the sources are matched afterwards, since other sources use
# the same numbers. Level 1 to 3 is critical, error and warning: none of these events is logged as information
# when it means trouble.
$ids = @($known | ForEach-Object { $_.Id } | Sort-Object -Unique)
$idQuery = ($ids | ForEach-Object { 'EventID={0}' -f $_ }) -join ' or '
$xpath = "*[System[($idQuery) and (Level=1 or Level=2 or Level=3) and TimeCreated[@SystemTime>='$sinceUtc']]]"
$records = @(Read-EventLog -LogName 'System' -XPath $xpath -Max $cap)

$groups = [ordered]@{}
foreach ($record in $records) {
    $source = $record.ProviderName
    $lookup = $source
    if ($controllers -contains $source) { $lookup = '(controller)' }
    $entry = @($known | Where-Object { $_.Source -eq $lookup -and $_.Id -eq $record.Id }) | Select-Object -First 1
    if ($null -ne $entry) {
        $device = Get-Device $record
        $key = ('{0}|{1}|{2}' -f $source, $record.Id, $device).ToLowerInvariant()
        if ($groups.Contains($key)) {
            $groups[$key].Count++
        } else {
            # The records come newest first, so this one is the group's latest.
            $groups[$key] = [pscustomobject]@{ Count = 1; Last = $record.TimeCreated; Fails = $entry.Fails; Source = $source; Id = $record.Id; What = $entry.What; Device = $device }
        }
    }
    $record.Dispose()
}

# Which disk "Harddisk1" is now, for the events that name one. A number can pass to another disk when disks come
# and go, so this says what has the number now, not what had it when the event was logged.
$disks = @{}
$disksKnown = $false
if (@($groups.Values | Where-Object { $_.Device -match 'Harddisk\d+' }).Count -gt 0) {
    try {
        if ($script:NoAnswer) { throw 'no answer' }
        $drives = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_DiskDrive'; ErrorAction = 'Stop' } $wmiSeconds)
        if ($script:NoAnswer) { throw 'no answer' }
        foreach ($disk in $drives) {
            $disks[[int]$disk.Index] = ('{0}, {1}' -f "$($disk.Model)".Trim(), $disk.InterfaceType)
        }
        $disksKnown = $true
    } catch {
        $disksKnown = $false
    }
}
foreach ($group in $groups.Values) {
    if ($group.Device -match '^\\Device\\Harddisk(\d+)\\') {
        $number = [int]$Matches[1]
        $group.Device = 'disk {0}' -f $number
        if ($disks.ContainsKey($number)) { $group.Device += ' (now: {0})' -f $disks[$number] } elseif ($disksKnown) { $group.Device += ' (not attached now)' }
    }
}

$sorted = @($groups.Values | Sort-Object -Property @{ Expression = 'Fails'; Descending = $true }, @{ Expression = 'Last'; Descending = $true })
$problems = @($sorted | Where-Object { $_.Fails })
$watch = @($sorted | Where-Object { -not $_.Fails })

Write-Output ('== Disk, controller and file system events of the last {0} days ==' -f $Days)
if ($sorted.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @($sorted | Select-Object -First 60 | ForEach-Object {
        [pscustomobject]@{
            Kind   = if ($_.Fails) { 'PROBLEM' } else { 'watch' }
            Count  = $_.Count
            Last   = Format-When $_.Last
            Source = $_.Source
            ID     = $_.Id
            What   = $_.What
            Device = $_.Device
        }
    })
    Write-Table $rows
    if ($sorted.Count -gt $rows.Count) { Write-Output ('... and {0} more rows.' -f ($sorted.Count - $rows.Count)) }
    if ($watch.Count -gt 0) {
        Write-Output 'A "watch" event does not fail the check: it is an early sign, or is also logged when a USB or virtual disk is taken away while in use.'
    }
}
if ($records.Count -ge $cap) { Write-Output ('Only the newest {0} events were read: older ones in the period are not counted.' -f $cap) }
Write-Output ''

$problemCount = 0
$problems | ForEach-Object { $problemCount += $_.Count }
$watchCount = 0
$watch | ForEach-Object { $watchCount += $_.Count }
if ($problems.Count -gt 0) {
    $latest = $problems[0]
    $where = ''
    if ($latest.Device -ne '') { $where = ' on ' + $latest.Device }
    $last = '{0} {1}, {2}{3}, at {4}' -f $latest.Source, $latest.Id, $latest.What, $where, (Format-When $latest.Last)
    Write-Output ('Result: {0} events of {1} kinds mean trouble with a disk or file system in the last {2} days; the latest: {3}.' -f $problemCount, $problems.Count, $Days, $last)
    exit 1
}
if ($watch.Count -gt 0) {
    Write-Output ('Result: no disk or file system error in the last {0} days, but {1} early signs of {2} kinds were logged (see above).' -f $Days, $watchCount, $watch.Count)
    exit 0
}
Write-Output ('Result: no disk, controller or file system error was logged in the last {0} days.' -f $Days)
exit 0
