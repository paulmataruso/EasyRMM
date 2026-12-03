<#
.SYNOPSIS
Lists the devices that Device Manager shows with a problem, and fails when there is one that nobody turned off.

.DESCRIPTION
EasyRMM built-in script win.hardware.device-problems-check. Read-only.
For each device with a problem: its name, class and what the problem code means. A device that somebody disabled is
listed, and does not fail the check.
Exit code 0: no device has a problem (disabled devices aside). Exit code 1: at least one device has a problem.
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
$maxRows = 200

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Device Manager's problem codes, in plain words.
$meanings = @{
    1  = 'not configured correctly'
    3  = 'its driver may be damaged, or memory is short'
    9  = 'Windows cannot identify it: the hardware reports no valid ID'
    10 = 'it cannot start'
    12 = 'it cannot find enough free resources'
    14 = 'it needs a restart of the computer to work'
    16 = 'Windows cannot identify all the resources it uses'
    18 = 'its driver has to be installed again'
    19 = 'its configuration in the registry is damaged'
    21 = 'Windows is removing it'
    22 = 'disabled'
    24 = 'it is not present, not working properly, or lacks drivers'
    28 = 'no driver is installed for it'
    29 = 'the firmware gave it no resources: it is turned off in the BIOS or UEFI setup'
    31 = 'Windows cannot load the drivers it needs'
    32 = 'its driver is disabled'
    33 = 'Windows cannot tell which resources it needs'
    34 = 'it has to be configured by hand'
    35 = 'the firmware lacks the information to configure it'
    36 = 'it asks for an interrupt that its slot cannot give'
    37 = 'its driver failed to start it'
    38 = 'an earlier copy of its driver is still in memory'
    39 = 'its driver is damaged or missing'
    40 = 'its service entry in the registry is missing or wrong'
    41 = 'its driver loaded, and the hardware was not found'
    42 = 'a device with the same identity is already running'
    43 = 'it reported a fault and Windows stopped it'
    44 = 'a program or service has shut it down'
    45 = 'not connected at the moment'
    46 = 'Windows is shutting down'
    47 = 'it is prepared for safe removal and has not been unplugged'
    48 = 'its driver is blocked because it is known to cause problems'
    49 = 'the registry''s system part is too large'
    50 = 'Windows cannot apply all of its settings'
    51 = 'it is waiting for another device to start'
    52 = 'the signature of its driver cannot be verified'
    53 = 'it is reserved for the kernel debugger'
    54 = 'it failed and is being reset'
    56 = 'Windows is still setting it up'
}
# Not faults: somebody turned the device off (22), or it is simply not plugged in (45).
$harmless = 22, 45

$devices = @(Get-Bounded -ClassName Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0')
$rows = @($devices | ForEach-Object {
        $code = [int]$_.ConfigManagerErrorCode
        $name = ("$($_.Name)").Trim()
        if ($name -eq '') { $name = ("$($_.Description)").Trim() }
        if ($name -eq '') { $name = 'unnamed device' }
        $class = ("$($_.PNPClass)").Trim()
        [pscustomobject]@{
            Device  = $name
            Class   = if ($class -ne '') { $class } else { 'none (no driver)' }
            Code    = $code
            Problem = if ($meanings.ContainsKey($code)) { $meanings[$code] } else { 'a problem this script has no words for' }
            Counts  = if ($harmless -contains $code) { 'no' } else { 'YES' }
            ID      = "$($_.DeviceID)"
        }
    } | Sort-Object -Property @{ Expression = 'Counts'; Descending = $true }, Class, Device)

$faults = @($rows | Where-Object { $_.Counts -eq 'YES' })
$others = $rows.Count - $faults.Count

Write-Output '== Devices with a problem =='
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First $maxRows)
    if ($rows.Count -gt $maxRows) { Write-Output ('... and {0} more, not shown.' -f ($rows.Count - $maxRows)) }
    Write-Output ''
    Write-Output 'Counts: whether the device fails this check. A device that was disabled, or is not connected, does not.'
}
Write-Output ''

if ($faults.Count -gt 0) {
    $named = @($faults | Select-Object -First 5 | ForEach-Object { '{0} (code {1}: {2})' -f $_.Device, $_.Code, $_.Problem })
    $more = if ($faults.Count -gt 5) { ', and {0} more' -f ($faults.Count - 5) } else { '' }
    Write-Output ('Result: devices with a problem: {0}: {1}{2}. Disabled or not connected: {3}.' -f $faults.Count, ($named -join '; '), $more, $others)
    exit 1
}
Write-Output ('Result: no device has a problem. Disabled or not connected: {0}.' -f $others)
exit 0
