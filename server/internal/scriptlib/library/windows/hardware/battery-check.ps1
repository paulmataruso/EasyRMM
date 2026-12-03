<#
.SYNOPSIS
Shows each battery's health (what it still holds against what it was designed to hold), cycles, charge and state.

.DESCRIPTION
EasyRMM built-in script win.hardware.battery-check. Read-only.
Health is the full-charge capacity as a percentage of the design capacity, as the battery itself reports them.
Exit code 0: every battery is at or above the limit, or the computer has no battery.
Exit code 1: a battery's health is below the limit.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 100)]
    [int]$MinHealthPercent = 60
)

$ErrorActionPreference = 'Stop'

function Get-Bounded {
    # The instances of a CIM class, asked for on a second thread and waited for no longer than the limit. A broken
    # WMI repository can leave a question unanswered for ever; then the script says so and fails, instead of
    # waiting for its whole timeout. An error (a class that is missing) is raised to the caller as usual.
    param([string]$ClassName, [string]$Namespace = 'root\cimv2', [string]$Filter = '', [int]$Seconds = 90)
    $shell = [powershell]::Create()
    [void]$shell.AddCommand('Get-CimInstance').AddParameter('Namespace', $Namespace).AddParameter('ClassName', $ClassName).AddParameter('ErrorAction', 'Stop')
    if ($Filter -ne '') { [void]$shell.AddParameter('Filter', $Filter) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        Write-Output ('Result: Windows did not answer in {0} seconds when asked for {1}, so this could not be read. Its management service (WMI) may be damaged.' -f $Seconds, $ClassName)
        exit 1
    }
    try { $shell.EndInvoke($pending) } finally { $shell.Dispose() }
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-BatteryData {
    # The instances of one of the battery driver's classes, by battery; nothing where the class is missing.
    param([string]$ClassName)
    $byName = @{}
    try {
        foreach ($instance in @(Get-Bounded -Namespace 'root\wmi' -ClassName $ClassName)) {
            $byName["$($instance.InstanceName)"] = $instance
        }
    } catch {
        $byName = @{}
    }
    $byName
}

$batteries = @(Get-Bounded -ClassName Win32_Battery)
$static = Get-BatteryData 'BatteryStaticData'
$full = Get-BatteryData 'BatteryFullChargedCapacity'
$cycles = Get-BatteryData 'BatteryCycleCount'
$state = Get-BatteryData 'BatteryStatus'

if ($batteries.Count -eq 0 -and $static.Count -eq 0) {
    Write-Output 'Result: does not apply: this computer has no battery.'
    exit 0
}

# What Windows says of a battery's state, by number.
$stateNames = @{
    1 = 'discharging'; 2 = 'on mains power'; 3 = 'fully charged'; 4 = 'low'; 5 = 'critical'; 6 = 'charging'; 7 = 'charging, high'
    8 = 'charging, low'; 9 = 'charging, critical'; 10 = 'not reported'; 11 = 'partially charged'
}

$rows = @()
$low = @()
if ($static.Count -gt 0) {
    $index = 0
    foreach ($name in @($static.Keys | Sort-Object)) {
        $design = [double]$static[$name].DesignedCapacity
        $fullCharge = if ($full.ContainsKey($name)) { [double]$full[$name].FullChargedCapacity } else { 0 }
        $health = $null
        if ($design -gt 0 -and $fullCharge -gt 0) { $health = [math]::Round(100 * $fullCharge / $design) }
        $cycleCount = if ($cycles.ContainsKey($name) -and $cycles[$name].CycleCount) { "$($cycles[$name].CycleCount)" } else { 'not reported' }
        # The charge and the state come from the battery that Windows lists in the same place.
        $windows = if ($index -lt $batteries.Count) { $batteries[$index] } else { $null }
        $charge = if ($null -ne $windows -and $null -ne $windows.EstimatedChargeRemaining) { '{0}%' -f $windows.EstimatedChargeRemaining } else { 'not reported' }
        $status = 'not reported'
        if ($state.ContainsKey($name)) {
            $status = if ($state[$name].Charging) { 'charging' } elseif ($state[$name].Discharging) { 'discharging' } elseif ($state[$name].PowerOnline) { 'on mains power' } else { 'idle' }
        } elseif ($null -ne $windows -and $stateNames.ContainsKey([int]$windows.BatteryStatus)) {
            $status = $stateNames[[int]$windows.BatteryStatus]
        }
        $battery = ("$($static[$name].DeviceName)").Trim()
        if ($battery -eq '' -and $null -ne $windows) { $battery = ("$($windows.Name)").Trim() }
        if ($battery -eq '') { $battery = 'battery {0}' -f ($index + 1) }
        $isLow = $null -ne $health -and $health -lt $MinHealthPercent
        if ($isLow) { $low += '{0} is at {1}%' -f $battery, $health }
        $rows += [pscustomobject]@{
            Battery      = $battery
            Maker        = if (("$($static[$name].ManufactureName)").Trim() -ne '') { ("$($static[$name].ManufactureName)").Trim() } else { 'not reported' }
            'Design mWh' = if ($design -gt 0) { [long]$design } else { 'not reported' }
            'Full mWh'   = if ($fullCharge -gt 0) { [long]$fullCharge } else { 'not reported' }
            Health       = if ($null -ne $health) { '{0}%' -f $health } else { 'not reported' }
            Cycles       = $cycleCount
            Charge       = $charge
            Status       = $status
            State        = if ($isLow) { 'LOW' } elseif ($null -eq $health) { 'unknown' } else { 'ok' }
        }
        $index++
    }
} else {
    # A battery whose driver gives no capacities, such as an uninterruptible power supply on USB.
    foreach ($windows in $batteries) {
        $rows += [pscustomobject]@{
            Battery      = ("$($windows.Name)").Trim()
            Maker        = 'not reported'
            'Design mWh' = 'not reported'
            'Full mWh'   = 'not reported'
            Health       = 'not reported'
            Cycles       = 'not reported'
            Charge       = if ($null -ne $windows.EstimatedChargeRemaining) { '{0}%' -f $windows.EstimatedChargeRemaining } else { 'not reported' }
            Status       = if ($stateNames.ContainsKey([int]$windows.BatteryStatus)) { $stateNames[[int]$windows.BatteryStatus] } else { 'not reported' }
            State        = 'unknown'
        }
    }
}

Write-Output '== Batteries =='
Write-Table $rows
Write-Output ''
Write-Output ('Health is what the battery holds when full, against what it was designed to hold. The limit is {0}%.' -f $MinHealthPercent)
Write-Output ''

$unknown = @($rows | Where-Object { $_.State -eq 'unknown' }).Count
if ($low.Count -gt 0) {
    Write-Output ('Result: below {0}% health: {1} (batteries checked: {2}).' -f $MinHealthPercent, ($low -join '; '), $rows.Count)
    exit 1
}
if ($unknown -eq $rows.Count) {
    Write-Output ('Result: the health cannot be judged: no battery reports its capacities (batteries: {0}).' -f $rows.Count)
    exit 0
}
Write-Output ('Result: no battery is below {0}% health (batteries checked: {1}; health not reported: {2}).' -f $MinHealthPercent, $rows.Count, $unknown)
exit 0
