<#
.SYNOPSIS
Lists the memory modules: slot, size, type, speed, maker and part number, and how many slots are free.

.DESCRIPTION
EasyRMM built-in script win.hardware.memory-modules. Read-only.
It shows what the firmware's tables say; a virtual machine, and some boards, say little, which is shown as not
reported. Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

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

function Format-Reported {
    # What the maker wrote into the firmware, or "not reported" when it is empty or one of the fillers makers leave there.
    param($Value)
    $text = ("$Value" -replace '[\x00-\x1f]', ' ').Trim()
    $fillers = '^(to be filled by o\.?e\.?m\.?|default string|not (specified|applicable|available)|none|n/?a|unknown|undefined|invalid|empty|0+|x+|\.+|-+|\[empty\]|no dimm|partnum\d*|sernum\d*|manufacturer\d*)$'
    if ($text -eq '' -or $text -match $fillers) { return 'not reported' }
    $text
}

# The memory type as the firmware's tables (SMBIOS) number it.
$typeNames = @{
    15 = 'SDRAM'; 17 = 'RDRAM'; 18 = 'DDR'; 19 = 'DDR2'; 20 = 'DDR2 FB-DIMM'; 24 = 'DDR3'; 25 = 'FBD2'; 26 = 'DDR4'; 27 = 'LPDDR'
    28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 31 = 'non-volatile'; 32 = 'HBM'; 33 = 'HBM2'; 34 = 'DDR5'; 35 = 'LPDDR5'; 36 = 'HBM3'
}
# The module's form as Windows numbers it.
$formNames = @{ 7 = 'SIMM'; 8 = 'DIMM'; 11 = 'RIMM'; 12 = 'SODIMM'; 13 = 'SRIMM' }

$modules = @(Get-Bounded -ClassName Win32_PhysicalMemory | Sort-Object -Property DeviceLocator, BankLabel)
$arrays = @(Get-Bounded -ClassName Win32_PhysicalMemoryArray | Where-Object { $null -eq $_.Use -or $_.Use -eq 3 })

if ($modules.Count -eq 0) {
    # Nothing to list: say what Windows has, and stop.
    $usableGb = [math]::Round((Get-Bounded -ClassName Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    Write-Output ('Result: the firmware does not describe the memory modules of this computer; Windows can use {0} GB.' -f $usableGb)
    exit 0
}

Write-Output '== Memory modules =='
Write-Table ($modules | ForEach-Object {
        $slot = Format-Reported $_.DeviceLocator
        $bank = Format-Reported $_.BankLabel
        if ($bank -ne 'not reported') { $slot = '{0} ({1})' -f $slot, $bank }
        $type = [int]$_.SMBIOSMemoryType
        $form = [int]$_.FormFactor
        # The speed the module runs at; where that is not known, the speed it is made for.
        $speed = if ($_.ConfiguredClockSpeed) { $_.ConfiguredClockSpeed } else { $_.Speed }
        [pscustomobject]@{
            Slot          = $slot
            'Size GB'     = [math]::Round($_.Capacity / 1GB, 1)
            Type          = if ($typeNames.ContainsKey($type)) { $typeNames[$type] } else { 'not reported' }
            Form          = if ($formNames.ContainsKey($form)) { $formNames[$form] } else { 'not reported' }
            'Speed MHz'   = if ($speed) { $speed } else { 'not reported' }
            Maker         = Format-Reported $_.Manufacturer
            'Part number' = Format-Reported $_.PartNumber
            Serial        = Format-Reported $_.SerialNumber
        }
    })
Write-Output ''

$installedGb = [math]::Round((($modules | Measure-Object -Property Capacity -Sum).Sum) / 1GB, 1)
$slots = ($arrays | Measure-Object -Property MemoryDevices -Sum).Sum
# The most the board takes, in kilobytes; the larger number is used where the older one cannot hold it.
$maxKb = 0
foreach ($array in $arrays) {
    if ($array.MaxCapacityEx) { $maxKb += $array.MaxCapacityEx } elseif ($array.MaxCapacity) { $maxKb += $array.MaxCapacity }
}
$slotsText = if ($slots) { "$slots" } else { 'not reported' }
$freeText = if ($slots) { "$([math]::Max(0, $slots - $modules.Count))" } else { 'not reported' }
$maxText = if ($maxKb -gt 0) { '{0} GB' -f [math]::Round($maxKb / 1MB, 1) } else { 'not reported' }

Write-Output '== Slots =='
Write-Output ('{0,-22} {1} GB (modules: {2})' -f 'Installed:', $installedGb, $modules.Count)
Write-Output ('{0,-22} {1}' -f 'Slots in all:', $slotsText)
Write-Output ('{0,-22} {1}' -f 'Slots free:', $freeText)
Write-Output ('{0,-22} {1}' -f 'Most the board takes:', $maxText)
Write-Output 'These figures are what the firmware says; the board''s manual has the last word on what it takes.'
Write-Output ''

Write-Output ('Result: {0} GB of memory (modules: {1}); slots: {2}, free: {3}; most the board takes: {4}.' -f $installedGb, $modules.Count, $slotsText, $freeText, $maxText)
exit 0
