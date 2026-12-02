<#
.SYNOPSIS
Shows this Hyper-V host and its virtual machines: state, uptime, processor and memory use, integration services, replication and checkpoints.

.DESCRIPTION
EasyRMM built-in script win.server.hyper-v-vms. Read-only.
Exit code 0: the list was made; also when Hyper-V is not installed on this computer.
Exit code 1: Hyper-V is installed but its management service is stopped or cannot be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The most virtual machines listed.
$maxRows = 200

function Write-Table {
    # -Property * because a table that is not told its columns shows the first ten only, and one here has eleven.
    param($Rows)
    ($Rows | Format-Table -Property * -AutoSize | Out-String -Width 250).Trim() -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-20} {1}' -f ($Name + ':'), $Value)
}

function Format-Gb {
    param($Bytes)
    if ($null -eq $Bytes) { return $null }
    [math]::Round([double]$Bytes / 1GB, 1)
}

$service = Get-Service -Name 'vmms' -ErrorAction SilentlyContinue
if ($null -eq $service) {
    Write-Output 'Result: this computer is not a Hyper-V host (the Hyper-V role is not installed), so there is nothing to list.'
    exit 0
}
# The cmdlets are named with their module: other products have a Get-VM of their own.
if (-not (Get-Command -Name Get-VM -Module Hyper-V -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Hyper-V is installed, but its PowerShell cmdlets are not (the feature "Hyper-V Module for Windows PowerShell"), so the virtual machines cannot be listed.'
    exit 1
}
if ($service.Status -ne 'Running') {
    Write-Output ('Result: the Hyper-V Virtual Machine Management service is {0}: the virtual machines cannot be listed.' -f "$($service.Status)".ToLowerInvariant())
    exit 1
}

try {
    $hostInfo = Hyper-V\Get-VMHost
    $switches = @(Hyper-V\Get-VMSwitch | Sort-Object -Property Name)
    $machines = @(Hyper-V\Get-VM | Sort-Object -Property Name)
    $checkpoints = @{}
    foreach ($checkpoint in @(Hyper-V\Get-VMSnapshot -VMName '*')) {
        $checkpoints["$($checkpoint.VMId)"] = 1 + [int]$checkpoints["$($checkpoint.VMId)"]
    }
} catch {
    Write-Output ('Result: Hyper-V did not answer: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}

$now = Get-Date
$running = @($machines | Where-Object { "$($_.State)" -eq 'Running' })
$assigned = ($running | Measure-Object -Property MemoryAssigned -Sum).Sum

Write-Output '== Host =='
Write-Pair 'Name' $env:COMPUTERNAME
Write-Pair 'Logical processors' $hostInfo.LogicalProcessorCount
Write-Pair 'Memory' ('{0} GB, of which {1} GB is assigned to running virtual machines' -f (Format-Gb $hostInfo.MemoryCapacity), (Format-Gb ([double]$assigned)))
Write-Output ''

Write-Output '== Virtual switches =='
if ($switches.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table @($switches | ForEach-Object { [pscustomobject]@{ Switch = $_.Name; Kind = "$($_.SwitchType)"; 'Network adapter' = $_.NetAdapterInterfaceDescription } })
}
Write-Output ''

Write-Output '== Virtual machines =='
$withCheckpoints = 0
$unhealthy = @()
if ($machines.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @()
    foreach ($machine in $machines) {
        $isRunning = ("$($machine.State)" -eq 'Running')
        $since = ''
        if ($isRunning -and $machine.Uptime -is [timespan]) { $since = ($now - $machine.Uptime).ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
        $integration = "$($machine.IntegrationServicesState)"
        if ($integration -eq '') { $integration = "$($machine.IntegrationServicesVersion)" }
        # Replication that is not set up reports the state Disabled; its health then means nothing.
        $replication = 'none'
        if ("$($machine.ReplicationState)" -ne '' -and "$($machine.ReplicationState)" -ne 'Disabled') {
            $replication = '{0} ({1})' -f $machine.ReplicationHealth, $machine.ReplicationState
            if ("$($machine.ReplicationHealth)" -ne 'Normal') { $unhealthy += $machine.Name }
        }
        $count = [int]$checkpoints["$($machine.VMId)"]
        if ($count -gt 0) { $withCheckpoints++ }
        $rows += [pscustomobject]@{
            'Virtual machine'      = $machine.Name
            State                  = "$($machine.State)"
            'Up since'             = $since
            'CPU %'                = if ($isRunning) { $machine.CPUUsage } else { $null }
            Processors             = $machine.ProcessorCount
            'Memory GB'            = if ($isRunning) { Format-Gb $machine.MemoryAssigned } else { $null }
            'Wanted GB'            = if ($isRunning -and $machine.DynamicMemoryEnabled) { Format-Gb $machine.MemoryDemand } else { $null }
            Generation             = $machine.Generation
            'Integration services' = $integration
            Replication            = $replication
            Checkpoints            = $count
        }
    }
    Write-Table @($rows | Select-Object -First $maxRows)
    if ($rows.Count -gt $maxRows) { Write-Output ('... and {0} more virtual machines.' -f ($rows.Count - $maxRows)) }
    Write-Output '"Wanted GB" is what a machine with dynamic memory asks for now.'
}
Write-Output ''

$result = 'Result: {0} virtual machines, {1} running, on a host with {2} logical processors and {3} GB of memory' -f $machines.Count, $running.Count, $hostInfo.LogicalProcessorCount, (Format-Gb $hostInfo.MemoryCapacity)
$result += '; {0} have checkpoints.' -f $withCheckpoints
if ($unhealthy.Count -gt 0) { $result += ' ATTENTION: replication is not healthy for {0}.' -f ($unhealthy -join ', ') }
Write-Output $result
exit 0
