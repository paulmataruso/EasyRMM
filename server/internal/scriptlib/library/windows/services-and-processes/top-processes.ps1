<#
.SYNOPSIS
Shows the processes that use the most processor time over a short sample, and the ones that use the most memory.

.DESCRIPTION
EasyRMM built-in script win.services.top-processes. Read-only.
Processor use is measured between two readings and given in percent of the whole computer (all its processors).
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 50)]
    [int]$Top = 15,

    [ValidateRange(1, 60)]
    [int]$SampleSeconds = 5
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
Start-GiveUp -Seconds 200 -Text 'Windows'' management service (WMI) did not answer within 200 seconds, so the processes could not be measured. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    # The first column is a number, which PowerShell aligns to the right: only empty lines are dropped, so that the
    # spaces before the first heading stay and the headings stand over their columns.
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

function Get-Owner {
    # Who a process runs as, asked for one process. It answers for most of the protected processes too.
    param([int]$Id)
    try {
        $owner = Invoke-CimMethod -Query ('SELECT Handle FROM Win32_Process WHERE ProcessId = {0}' -f $Id) -MethodName GetOwner
        if ($owner.ReturnValue -eq 0) { return ('{0}\{1}' -f $owner.Domain, $owner.User) }
    } catch {
        return ''
    }
    ''
}

function Get-Reading {
    # Every process with the processor time it has used so far. The command line is not asked for.
    $reading = @{ At = Get-Date; Processes = @{} }
    $wanted = 'ProcessId', 'Name', 'CreationDate', 'KernelModeTime', 'UserModeTime', 'WorkingSetSize', 'PrivatePageCount'
    foreach ($process in Get-CimInstance -ClassName Win32_Process -Property $wanted) {
        $reading.Processes[[int]$process.ProcessId] = $process
    }
    $reading
}

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
$processors = [int]$computer.NumberOfLogicalProcessors
if ($processors -lt 1) { $processors = [Environment]::ProcessorCount }

$first = Get-Reading
Start-Sleep -Seconds $SampleSeconds
$second = Get-Reading
$os = Get-CimInstance -ClassName Win32_OperatingSystem

# Who each process runs as. Windows does not say it for a few of its own protected processes.
$users = @{}
try {
    foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue)) {
        $users[[int]$process.Id] = $process.UserName
    }
} catch {
    # Without the rights to ask, the tables come without the user.
    $users = @{}
}

# Processor time is counted in units of 100 nanoseconds, summed over all processors.
$capacity = ($second.At - $first.At).Ticks * $processors
$idlePercent = $null
$rows = @(foreach ($id in $second.Processes.Keys) {
        $now = $second.Processes[$id]
        $used = [double]$now.KernelModeTime + [double]$now.UserModeTime
        $before = $first.Processes[$id]
        # The same number with another start time is another process: Windows uses the numbers again.
        if ($null -ne $before -and $before.CreationDate -eq $now.CreationDate) {
            $used -= [double]$before.KernelModeTime + [double]$before.UserModeTime
        }
        $percent = [math]::Round(100 * [math]::Max(0, $used) / $capacity, 1)
        if ($id -eq 0) {
            # The "System Idle Process" is the time the processors did nothing.
            $idlePercent = $percent
            continue
        }
        [pscustomobject]@{
            PID              = $id
            Name             = $now.Name
            User             = [string]$users[$id]
            'CPU %'          = $percent
            'Working set MB' = [math]::Round($now.WorkingSetSize / 1MB, 1)
            'Private MB'     = [math]::Round($now.PrivatePageCount / 1MB, 1)
        }
    })

$busy = if ($null -ne $idlePercent) {
    [math]::Round([math]::Max(0, 100 - $idlePercent))
} else {
    [math]::Round([math]::Min(100, ($rows | Measure-Object -Property 'CPU %' -Sum).Sum))
}
$totalGb = [math]::Round($os.TotalVisibleMemorySize * 1KB / 1GB, 1)
$usedGb = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) * 1KB / 1GB, 1)
$usedPercent = [math]::Round(100 * ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize)

$byProcessor = @($rows | Where-Object { $_.'CPU %' -gt 0 } | Sort-Object -Property @{ Expression = 'CPU %'; Descending = $true }, PID | Select-Object -First $Top)
$byMemory = @($rows | Sort-Object -Property @{ Expression = 'Working set MB'; Descending = $true }, PID | Select-Object -First $Top)
foreach ($row in $byProcessor + $byMemory) {
    if (-not $row.User) { $row.User = Get-Owner -Id $row.PID }
}

$unit = if ($SampleSeconds -eq 1) { 'second' } else { 'seconds' }
Write-Output ('Sampled for {0} {1}: {2} processes, {3} logical processors.' -f $SampleSeconds, $unit, $rows.Count, $processors)
Write-Output ('Processor in use: {0}% of the whole computer. Memory in use: {1} of {2} GB ({3}%).' -f $busy, $usedGb, $totalGb, $usedPercent)
$listed = [math]::Round(($rows | Measure-Object -Property 'CPU %' -Sum).Sum)
if ($busy - $listed -ge 10) {
    Write-Output ('About {0}% went to processes that started or ended during the sample; the tables cannot show those.' -f ($busy - $listed))
}
Write-Output ''

Write-Output ('== By processor use over the sample (top {0}) ==' -f $Top)
if ($byProcessor.Count -eq 0) {
    Write-Output 'No process used a measurable share of the processor.'
} else {
    Write-Table ($byProcessor | Select-Object -Property PID, Name, User, 'CPU %', 'Working set MB')
}
Write-Output ''

Write-Output ('== By memory (top {0}) ==' -f $Top)
Write-Table ($byMemory | Select-Object -Property PID, Name, User, 'Working set MB', 'Private MB', 'CPU %')
Write-Output ''

$most = if ($byProcessor.Count -gt 0) { '{0} (PID {1}) used the most with {2}%' -f $byProcessor[0].Name, $byProcessor[0].PID, $byProcessor[0].'CPU %' } else { 'no process stood out' }
Write-Output ('Result: processor {0}% in use, {1}; memory {2}% in use, the most by {3} (PID {4}) with {5} MB.' -f $busy, $most, $usedPercent, $byMemory[0].Name, $byMemory[0].PID, $byMemory[0].'Working set MB')
exit 0
