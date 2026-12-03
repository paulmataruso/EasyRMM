<#
.SYNOPSIS
Shows the health of every physical disk and fails when one is not healthy, predicts its failure or is worn out.

.DESCRIPTION
EasyRMM built-in script win.hardware.disk-health-check. Read-only.
For each disk: health and status as Windows judges them, the reliability counters the drive reports (wear,
temperature, read and write errors, power-on hours) and whether the drive predicts its own failure (SMART).
Windows' storage service is asked on a second thread, and the script waits for each answer only so long: when no
answer comes, the check says so and fails within a minute or two, instead of waiting for its whole timeout.
Exit code 0: every disk is fine. Exit code 1: a disk is not healthy, predicts failure or is worn 90% or more; or
Windows' storage service did not answer or could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$wearLimit = 90
# The seconds to wait for the list of disks, and for each answer after it.
$listSeconds = 90
$nextSeconds = 45

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-Counter {
    param($Value, [string]$Unit = '')
    if ($null -eq $Value) { return 'not reported' }
    '{0}{1}' -f $Value, $Unit
}

# A second place to run commands in, opened once and used for every question. A time limit on the question itself
# does not hold for a question to this computer's own Windows, so the answer is waited for from here instead.
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question can be asked.
    param([string]$Command, [hashtable]$Parameters, [int]$Seconds)
    $script:NoAnswer = $false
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

function Exit-NoAnswer {
    # The one way out when Windows' storage service does not answer.
    param([string]$Asked, [int]$Seconds)
    Write-Output ('Result: Windows'' storage service did not answer in {0} seconds ({1}), so the disks could not be checked. Look at the computer: a disk or a virtual disk may have stopped responding.' -f $Seconds, $Asked)
    exit 1
}

# The words for the numbers in which Windows' storage service answers.
$healthNames = @{ 0 = 'healthy'; 1 = 'warning'; 2 = 'unhealthy'; 5 = 'unknown' }
$statusNames = @{
    1 = 'other'; 2 = 'OK'; 3 = 'degraded'; 4 = 'stressed'; 5 = 'predictive failure'; 6 = 'error'; 7 = 'non-recoverable error'; 8 = 'starting'
    9 = 'stopping'; 10 = 'stopped'; 11 = 'in service'; 12 = 'no contact'; 13 = 'lost communication'; 14 = 'aborted'; 15 = 'dormant'
    53250 = 'removing from pool'; 53251 = 'in maintenance mode'; 53252 = 'updating firmware'; 53253 = 'device hardware error'
    53254 = 'not usable'; 53255 = 'transient error'
}
$busNames = @{
    1 = 'SCSI'; 2 = 'ATAPI'; 3 = 'ATA'; 4 = 'IEEE 1394'; 5 = 'SSA'; 6 = 'Fibre Channel'; 7 = 'USB'; 8 = 'RAID'; 9 = 'iSCSI'; 10 = 'SAS'
    11 = 'SATA'; 12 = 'SD'; 13 = 'MMC'; 14 = 'virtual'; 15 = 'disk image'; 16 = 'Storage Spaces'; 17 = 'NVMe'; 19 = 'UFS'
}
$kindNames = @{ 3 = 'hard disk'; 4 = 'SSD'; 5 = 'storage-class memory' }

# --- Which disks are there, and how does Windows judge them?
try {
    $all = @(Invoke-Question 'Get-CimInstance' @{ Namespace = 'root\Microsoft\Windows\Storage'; ClassName = 'MSFT_PhysicalDisk'; ErrorAction = 'Stop' } $listSeconds |
            Sort-Object -Property { "$($_.DeviceId)".PadLeft(6, '0') })
} catch {
    $reason = if ($null -ne $_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
    Write-Output ('Result: Windows'' storage service could not be asked about the disks: {0}' -f ($reason -replace '\s+', ' ').Trim())
    exit 1
}
if ($script:NoAnswer) { Exit-NoAnswer 'asked for the list of disks' $listSeconds }

# A mounted disk image (bus type 15, a virtual disk in a file) is not a disk to judge: the disk its file is on is.
$disks = @($all | Where-Object { [int]$_.BusType -ne 15 })
$images = $all.Count - $disks.Count
if ($disks.Count -eq 0) {
    Write-Output 'Result: Windows reports no physical disk on this computer, so there is nothing to check.'
    exit 0
}

# --- Each drive's own counters. An error is a drive that has none; no answer ends the check.
$counterOf = @{}
foreach ($disk in $disks) {
    $number = "$($disk.DeviceId)"
    try {
        $counterOf[$number] = @(Invoke-Question 'Get-CimAssociatedInstance' @{ InputObject = $disk; ResultClassName = 'MSFT_StorageReliabilityCounter'; ErrorAction = 'Stop' } $nextSeconds) | Select-Object -First 1
    } catch {
        $counterOf[$number] = $null
    }
    if ($script:NoAnswer) { Exit-NoAnswer ('asked for the counters of disk {0}, {1}' -f $number, ("$($disk.FriendlyName)" -replace '\s+', ' ').Trim()) $nextSeconds }
}

# --- Each drive's own failure prediction (SMART), which the disk driver reports under the drive's device ID.
$predictions = @{}
try {
    $drives = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_DiskDrive'; ErrorAction = 'Stop' } $nextSeconds)
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the disk drives' $nextSeconds }
    $numberByDevice = @{}
    foreach ($drive in $drives) {
        if ($drive.PNPDeviceID) { $numberByDevice["$($drive.PNPDeviceID)".ToUpperInvariant()] = "$($drive.Index)" }
    }
    $statuses = @(Invoke-Question 'Get-CimInstance' @{ Namespace = 'root\wmi'; ClassName = 'MSStorageDriver_FailurePredictStatus'; ErrorAction = 'Stop' } $nextSeconds)
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the drives'' failure predictions' $nextSeconds }
    foreach ($status in $statuses) {
        $device = ("$($status.InstanceName)" -replace '_\d+$', '').ToUpperInvariant()
        if ($numberByDevice.ContainsKey($device)) { $predictions[$numberByDevice[$device]] = [bool]$status.PredictFailure }
    }
} catch {
    # No drive here reports a prediction: normal for a virtual disk and behind many controllers.
    $predictions = @{}
}

$problems = @()
$rows = @($disks | ForEach-Object {
        $number = "$($_.DeviceId)"
        $model = ("$($_.FriendlyName)" -replace '\s+', ' ').Trim()
        $found = @()
        $counters = $counterOf[$number]

        $healthCode = [int]$_.HealthStatus
        $statusCodes = @($_.OperationalStatus | ForEach-Object { [int]$_ })
        $health = if ($healthNames.ContainsKey($healthCode)) { $healthNames[$healthCode] } else { 'health {0}' -f $healthCode }
        $status = @($statusCodes | ForEach-Object { if ($statusNames.ContainsKey($_)) { $statusNames[$_] } else { 'status {0}' -f $_ } }) -join ', '
        if ($status -eq '') { $status = 'not reported' }
        if ($healthCode -eq 1 -or $healthCode -eq 2) { $found += 'its health is {0} ({1})' -f $health, $status }
        if ($statusCodes -contains 5) { $found += 'Windows expects it to fail' }
        $predicts = 'not reported'
        if ($predictions.ContainsKey($number)) {
            $predicts = if ($predictions[$number]) { 'YES' } else { 'no' }
            if ($predictions[$number]) { $found += 'the drive predicts its own failure' }
        }
        $wear = if ($null -ne $counters) { $counters.Wear } else { $null }
        if ($null -ne $wear -and $wear -ge $wearLimit) { $found += 'it is worn {0}%' -f $wear }
        # A temperature of 0 is a drive that does not report one.
        $temperature = if ($null -ne $counters -and $counters.Temperature) { $counters.Temperature } else { $null }
        if ($found.Count -gt 0) { $problems += 'disk {0} ({1}): {2}' -f $number, $model, ($found -join ', ') }

        $bus = [int]$_.BusType
        $kind = [int]$_.MediaType
        $uncorrected = 'not reported'
        if ($null -ne $counters -and ($null -ne $counters.ReadErrorsUncorrected -or $null -ne $counters.WriteErrorsUncorrected)) {
            $uncorrected = '{0} read, {1} write' -f (Format-Counter $counters.ReadErrorsUncorrected), (Format-Counter $counters.WriteErrorsUncorrected)
        }
        [pscustomobject]@{
            Disk               = $number
            Model              = $model
            Kind               = if ($kindNames.ContainsKey($kind)) { $kindNames[$kind] } else { 'not reported' }
            Bus                = if ($busNames.ContainsKey($bus)) { $busNames[$bus] } else { 'not reported' }
            'Size GB'          = [math]::Round($_.Size / 1GB, 1)
            Health             = $health
            Status             = $status
            'Predicts failure' = $predicts
            State              = if ($found.Count -gt 0) { 'PROBLEM' } else { 'ok' }
            # The counters go in a second table: together they are too wide to read.
            Wear               = Format-Counter $wear '%'
            Temperature        = Format-Counter $temperature ' C'
            ReadErrors         = if ($null -ne $counters) { Format-Counter $counters.ReadErrorsTotal } else { 'not reported' }
            WriteErrors        = if ($null -ne $counters) { Format-Counter $counters.WriteErrorsTotal } else { 'not reported' }
            Uncorrected        = $uncorrected
            PowerOnHours       = if ($null -ne $counters) { Format-Counter $counters.PowerOnHours } else { 'not reported' }
        }
    })

Write-Output '== Physical disks =='
Write-Table ($rows | Select-Object -Property Disk, Model, Kind, Bus, 'Size GB', Health, Status, 'Predicts failure', State)
Write-Output ''
Write-Output '== Reliability counters, as the drives report them =='
Write-Table ($rows | Select-Object -Property Disk, Wear, Temperature,
    @{ Name = 'Read errors'; Expression = { $_.ReadErrors } }, @{ Name = 'Write errors'; Expression = { $_.WriteErrors } },
    @{ Name = 'Uncorrected errors'; Expression = { $_.Uncorrected } }, @{ Name = 'Power-on hours'; Expression = { $_.PowerOnHours } })
Write-Output ''
Write-Output ('Wear is the part of its rated life an SSD has used; {0}% or more fails this check. A drive behind a RAID controller, and a virtual disk, report little.' -f $wearLimit)
if ($images -gt 0) { Write-Output ('Not listed: mounted disk images (virtual disks in a file): {0}.' -f $images) }
Write-Output ''

if ($problems.Count -gt 0) {
    Write-Output ('Result: PROBLEM on {0} of {1} disks: {2}.' -f $problems.Count, $rows.Count, ($problems -join '; '))
    exit 1
}
Write-Output ('Result: no disk has a problem (disks checked: {0}).' -f $rows.Count)
exit 0
