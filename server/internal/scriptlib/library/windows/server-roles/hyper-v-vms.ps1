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
    ($Rows | Format-Table -Property * -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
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

# A role's own service may stop answering on the very computer this script is run on to find out why, and a time
# limit on the question itself does not hold for it. So each question is put on a second thread and waited for only
# so long; without an answer the check says so and ends, instead of waiting for its whole timeout.
$questionSeconds = 60
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false
$script:Waited = $questionSeconds

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question can be asked. An error of the command is thrown here as it is.
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $questionSeconds)
    $script:NoAnswer = $false
    $script:Waited = $Seconds
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        throw $cause
    } finally {
        $shell.Dispose()
    }
}

function Exit-NoAnswer {
    # The one way out when a question is not answered in time.
    param([string]$Asked, [string]$Consequence)
    Write-Output ('Result: Windows did not answer in {0} seconds ({1}), {2}. Look at the computer: the service may be stuck.' -f $script:Waited, $Asked, $Consequence)
    exit 1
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
    $hostInfo = @(Invoke-Question 'Hyper-V\Get-VMHost') | Select-Object -First 1
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the host' 'so the virtual machines could not be listed' }
    $switches = @(Invoke-Question 'Hyper-V\Get-VMSwitch')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the virtual switches' 'so the virtual machines could not be listed' }
    $switches = @($switches | Sort-Object -Property Name)
    $machines = @(Invoke-Question 'Hyper-V\Get-VM')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the virtual machines' 'so the virtual machines could not be listed' }
    $machines = @($machines | Sort-Object -Property Name)
    $checkpoints = @{}
    $snapshots = @(Invoke-Question 'Hyper-V\Get-VMSnapshot' @{ VMName = '*' })
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the checkpoints' 'so the virtual machines could not be listed' }
    foreach ($checkpoint in $snapshots) {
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
