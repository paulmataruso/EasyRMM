<#
.SYNOPSIS
Measures the computer for a short while: processor, memory, each disk, each network adapter and the heaviest processes.

.DESCRIPTION
EasyRMM built-in script win.services.performance-snapshot. Read-only.
The numbers are averages between two readings of Windows' performance data, taken through its CIM classes, which
are the same in every language of Windows.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(5, 60)]
    [int]$SampleSeconds = 10
)

$ErrorActionPreference = 'Stop'

function Start-GiveUp {
    # A question to Windows' management service (WMI) or to the Task Scheduler has no time limit of its own, and
    # either can stop answering. A second thread waits for the script to be done asking, and ends the run with a
    # Result line when that takes too long. $script:Answered.Set() calls it off.
    param([int]$Seconds, [string]$Text)
    $script:Answered = New-Object -TypeName System.Threading.ManualResetEvent -ArgumentList $false
    $watch = [powershell]::Create()
    [void]$watch.AddScript({
            param($answered, $limit, $line)
            if (-not $answered.WaitOne(1000 * $limit)) {
                [Console]::Out.WriteLine($line)
                [Console]::Out.Flush()
                [Environment]::Exit(1)
            }
        }).AddArgument($script:Answered).AddArgument($Seconds).AddArgument($Text)
    [void]$watch.BeginInvoke()
    # Windows PowerShell does not end while that thread waits, once a CIM cmdlet has been used: it is called off
    # as the host exits. A dry run must not stop this registration, so the preference is off for it.
    $WhatIfPreference = $false
    Set-Variable -Name EasyRMMAnswered -Value $script:Answered -Scope Global
    [void](Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { [void](Get-Variable -Name EasyRMMAnswered -Scope Global -ValueOnly).Set() })
}
Start-GiveUp -Seconds 250 -Text 'Windows'' management service (WMI) did not answer within 250 seconds, so the performance could not be measured. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

function Get-Raw {
    # The raw counters of one class, by instance name. Nothing when Windows has none (counters can be damaged).
    param([string]$Class)
    $byName = @{}
    foreach ($instance in @(Get-CimInstance -ClassName $Class -ErrorAction SilentlyContinue)) {
        $key = if ($instance.PSObject.Properties['Name'] -and $instance.Name) { [string]$instance.Name } else { '_' }
        $byName[$key] = $instance
    }
    $byName
}

function Get-Delta {
    # The growth of a counter between two readings. A 32-bit counter that started again from zero is put right.
    param($Now, $Before, [string]$Property)
    $delta = [double]$Now.$Property - [double]$Before.$Property
    if ($delta -lt 0) { $delta += 4294967296 }
    $delta
}

function Get-PerSecond {
    # A counter that only ever grows, as a rate: its growth by the time between the two readings.
    param($Now, $Before, [string]$Property)
    $seconds = ([double]$Now.Timestamp_PerfTime - [double]$Before.Timestamp_PerfTime) / [double]$Now.Frequency_PerfTime
    if ($seconds -le 0) { return 0 }
    (Get-Delta $Now $Before $Property) / $seconds
}

function Get-Processes {
    # Every process with the processor time it has used so far. The command line is not asked for.
    $reading = @{ At = Get-Date; Processes = @{} }
    foreach ($process in Get-CimInstance -ClassName Win32_Process -Property ProcessId, Name, CreationDate, KernelModeTime, UserModeTime, WorkingSetSize) {
        $reading.Processes[[int]$process.ProcessId] = $process
    }
    $reading
}

function Get-Reading {
    @{
        Processor = Get-Raw 'Win32_PerfRawData_PerfOS_Processor'
        Memory    = Get-Raw 'Win32_PerfRawData_PerfOS_Memory'
        Disk      = Get-Raw 'Win32_PerfRawData_PerfDisk_PhysicalDisk'
        Network   = Get-Raw 'Win32_PerfRawData_Tcpip_NetworkInterface'
        Processes = Get-Processes
    }
}

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
$processors = [int]$computer.NumberOfLogicalProcessors
if ($processors -lt 1) { $processors = [Environment]::ProcessorCount }

$first = Get-Reading
# The processor queue is a number of the moment: it is read once a second and averaged.
$queue = @()
$until = (Get-Date).AddSeconds($SampleSeconds)
while ((Get-Date) -lt $until) {
    Start-Sleep -Seconds 1
    $system = Get-CimInstance -ClassName Win32_PerfRawData_PerfOS_System -ErrorAction SilentlyContinue
    if ($null -ne $system) { $queue += [int]$system.ProcessorQueueLength }
}
$second = Get-Reading
$os = Get-CimInstance -ClassName Win32_OperatingSystem

$notes = @()

Write-Output ('Measured for {0} seconds on {1}.' -f $SampleSeconds, (Get-Date).ToString('yyyy-MM-dd HH:mm'))
Write-Output ''

Write-Output '== Processor =='
$busy = $null
$now = $second.Processor['_Total']
$before = $first.Processor['_Total']
if ($null -ne $now -and $null -ne $before) {
    # The counter holds the time the processors were idle; what is left of the elapsed time was work.
    $elapsed = [double]$now.Timestamp_Sys100NS - [double]$before.Timestamp_Sys100NS
    if ($elapsed -gt 0) {
        $busy = [math]::Round([math]::Min(100, [math]::Max(0, 100 * (1 - (Get-Delta $now $before 'PercentProcessorTime') / $elapsed))))
    }
}
if ($null -ne $busy) {
    Write-Pair 'In use' ('{0}% on average, of {1} logical processors' -f $busy, $processors)
    if ($busy -ge 90) { $notes += 'the processor is {0}% in use' -f $busy }
} else {
    Write-Pair 'In use' 'Windows gave no numbers'
}
if ($queue.Count -gt 0) {
    $measured = $queue | Measure-Object -Average -Maximum
    $average = [math]::Round($measured.Average, 1)
    Write-Pair 'Queue' ('{0} threads waiting for a processor on average, {1} at most' -f $average, $measured.Maximum)
    if ($average -gt 2 * $processors) { $notes += '{0} threads wait for a processor on average' -f $average }
}
Write-Output ''

Write-Output '== Memory =='
$totalKb = [double]$os.TotalVisibleMemorySize
$usedKb = $totalKb - [double]$os.FreePhysicalMemory
$usedPercent = [math]::Round(100 * $usedKb / $totalKb)
Write-Pair 'In use' ('{0} of {1} GB ({2}%)' -f [math]::Round($usedKb * 1KB / 1GB, 1), [math]::Round($totalKb * 1KB / 1GB, 1), $usedPercent)
Write-Pair 'Available' ('{0} GB' -f [math]::Round([double]$os.FreePhysicalMemory * 1KB / 1GB, 1))
if ($usedPercent -ge 90) { $notes += 'memory is {0}% in use' -f $usedPercent }
$now = $second.Memory['_']
$before = $first.Memory['_']
if ($null -ne $now -and $null -ne $before) {
    $commitPercent = [math]::Round(100 * [double]$now.CommittedBytes / [double]$now.CommitLimit)
    Write-Pair 'Committed' ('{0} of {1} GB ({2}%), which is memory promised to programs, in RAM or in the page file' -f [math]::Round([double]$now.CommittedBytes / 1GB, 1), [math]::Round([double]$now.CommitLimit / 1GB, 1), $commitPercent)
    Write-Pair 'Paging' ('{0} pages a second read from or written to disk' -f [math]::Round((Get-PerSecond $now $before 'PagesPersec')))
    if ($commitPercent -ge 90) { $notes += 'committed memory is at {0}% of its limit' -f $commitPercent }
}
Write-Output ''

Write-Output '== Disks =='
$disks = @(foreach ($name in ($second.Disk.Keys | Where-Object { $_ -ne '_Total' } | Sort-Object)) {
        $now = $second.Disk[$name]
        $before = $first.Disk[$name]
        if ($null -eq $before) { continue }
        $elapsed = [double]$now.Timestamp_Sys100NS - [double]$before.Timestamp_Sys100NS
        if ($elapsed -le 0) { continue }
        # Seconds per transfer: the time spent on transfers by the number of transfers in the sample.
        $transfers = Get-Delta $now $before 'AvgDisksecPerTransfer_Base'
        $response = if ($transfers -gt 0) { [math]::Round(1000 * (Get-Delta $now $before 'AvgDisksecPerTransfer') / [double]$now.Frequency_PerfTime / $transfers, 1) } else { 0 }
        $idleBase = Get-Delta $now $before 'PercentIdleTime_Base'
        $active = if ($idleBase -gt 0) { [math]::Round([math]::Min(100, [math]::Max(0, 100 * (1 - (Get-Delta $now $before 'PercentIdleTime') / $idleBase)))) } else { 0 }
        if ($transfers -gt 0 -and $response -ge 25) { $notes += 'disk {0} answers in {1} ms' -f $name, $response }
        if ($active -ge 90) { $notes += 'disk {0} is busy {1}% of the time' -f $name, $active }
        [pscustomobject]@{
            Disk          = $name
            'Read MB/s'   = [math]::Round((Get-PerSecond $now $before 'DiskReadBytesPersec') / 1MB, 2)
            'Write MB/s'  = [math]::Round((Get-PerSecond $now $before 'DiskWriteBytesPersec') / 1MB, 2)
            'Transfers/s' = [math]::Round((Get-PerSecond $now $before 'DiskTransfersPersec'))
            'Response ms' = $response
            Queue         = [math]::Round((Get-Delta $now $before 'AvgDiskQueueLength') / $elapsed, 2)
            'Busy %'      = $active
        }
    })
if ($disks.Count -gt 0) {
    Write-Table $disks
} else {
    Write-Output 'Windows gave no numbers for the disks.'
}
Write-Output ''

Write-Output '== Network adapters =='
$adapters = @(foreach ($name in ($second.Network.Keys | Sort-Object)) {
        $now = $second.Network[$name]
        $before = $first.Network[$name]
        if ($null -eq $before) { continue }
        # Tunnel adapters that Windows keeps and that never carried anything are left out.
        if ([double]$now.BytesTotalPersec -eq 0) { continue }
        [pscustomobject]@{
            Adapter           = $name
            'Received Mbit/s' = [math]::Round(8 * (Get-PerSecond $now $before 'BytesReceivedPersec') / 1e6, 2)
            'Sent Mbit/s'     = [math]::Round(8 * (Get-PerSecond $now $before 'BytesSentPersec') / 1e6, 2)
            'Link Mbit/s'     = [math]::Round([double]$now.CurrentBandwidth / 1e6)
            'Waiting packets' = $now.OutputQueueLength
        }
    })
if ($adapters.Count -gt 0) {
    Write-Table $adapters
} else {
    Write-Output 'No network adapter has carried anything.'
}
Write-Output ''

Write-Output '== Heaviest processes over the sample =='
# Processor time is counted in units of 100 nanoseconds, summed over all processors.
$capacity = ($second.Processes.At - $first.Processes.At).Ticks * $processors
$heaviest = @(foreach ($id in $second.Processes.Processes.Keys) {
        if ($id -eq 0) { continue }
        $now = $second.Processes.Processes[$id]
        $used = [double]$now.KernelModeTime + [double]$now.UserModeTime
        $before = $first.Processes.Processes[$id]
        # The same number with another start time is another process: Windows uses the numbers again.
        if ($null -ne $before -and $before.CreationDate -eq $now.CreationDate) {
            $used -= [double]$before.KernelModeTime + [double]$before.UserModeTime
        }
        [pscustomobject]@{
            Name        = $now.Name
            PID         = $id
            'CPU %'     = [math]::Round(100 * [math]::Max(0, $used) / $capacity, 1)
            'Memory MB' = [math]::Round($now.WorkingSetSize / 1MB, 1)
        }
    }) | Sort-Object -Property @{ Expression = 'CPU %'; Descending = $true }, @{ Expression = 'Memory MB'; Descending = $true } | Select-Object -First 5
Write-Table $heaviest
Write-Output ''

$summary = 'processor {0}%, memory {1}%' -f $(if ($null -ne $busy) { $busy } else { '?' }), $usedPercent
if ($notes.Count -gt 0) {
    Write-Output ('Result: {0}. Worth a look: {1}.' -f $summary, ($notes -join '; '))
} else {
    Write-Output ('Result: {0}; nothing stands out in {1} seconds.' -f $summary, $SampleSeconds)
}
exit 0
