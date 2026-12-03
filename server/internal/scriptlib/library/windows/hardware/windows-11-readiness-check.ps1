<#
.SYNOPSIS
Checks this computer's hardware against the requirements of Windows 11 and fails when one of them is not met.

.DESCRIPTION
EasyRMM built-in script win.hardware.windows-11-readiness-check. Read-only.
Checked: a 64-bit processor with two cores and 1 GHz, 4 GB of memory, a system disk of 64 GB, UEFI, Secure Boot
and a TPM 2.0. Not judged: whether Microsoft lists the processor model as supported; the script shows the
processor's name instead. It reports on a computer that runs Windows 11 already, too.
Exit code 0: every requirement checked is met. Exit code 1: at least one is not met, or could not be determined.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$script:Rows = @()
function Add-Requirement {
    # Met is $true, $false, or $null when the computer does not tell.
    param([string]$Name, [string]$Needed, [string]$Has, $Met)
    $script:Rows += [pscustomobject]@{
        Requirement     = $Name
        Needed          = $Needed
        'This computer' = $Has
        Met             = if ($null -eq $Met) { 'UNKNOWN' } elseif ($Met) { 'yes' } else { 'NO' }
    }
}

# A second place to run commands in, opened once: Windows' storage service is asked there, so that the check can stop
# waiting when a disk has stopped responding and no answer comes.
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question ends with the script, and
    # no further question can be asked.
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

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$system = Get-CimInstance -ClassName Win32_ComputerSystem

# --- Processor: 64-bit, two cores, 1 GHz.
$processors = @(Get-CimInstance -ClassName Win32_Processor)
$processorName = if ($processors.Count -gt 0) { ("$($processors[0].Name)" -replace '\s+', ' ').Trim() } else { 'not reported' }
if ($processors.Count -eq 0) {
    Add-Requirement 'Processor' '64-bit, 2 cores, 1 GHz' 'not reported' $null
} else {
    $cores = ($processors | Measure-Object -Property NumberOfCores -Sum).Sum
    $speed = ($processors | Measure-Object -Property MaxClockSpeed -Maximum).Maximum
    # The width of the processor itself; a 32-bit Windows can run on a 64-bit processor.
    $is64 = @($processors | Where-Object { $_.DataWidth -ne 64 }).Count -eq 0
    $has = '{0}, cores: {1}, {2} MHz' -f $(if ($is64) { '64-bit' } else { '32-bit' }), $cores, $speed
    Add-Requirement 'Processor' '64-bit, 2 cores, 1 GHz' $has ($is64 -and $cores -ge 2 -and $speed -ge 1000)
}

# --- Memory: 4 GB installed. The modules say what is installed; without them, what Windows can use, rounded up.
$moduleBytes = (@(Get-CimInstance -ClassName Win32_PhysicalMemory -ErrorAction SilentlyContinue) | Measure-Object -Property Capacity -Sum).Sum
if ($moduleBytes -gt 0) {
    Add-Requirement 'Memory' '4 GB' ('{0} GB' -f [math]::Round($moduleBytes / 1GB, 1)) ($moduleBytes -ge 4GB)
} else {
    $usable = [double]$system.TotalPhysicalMemory
    Add-Requirement 'Memory' '4 GB' ('{0} GB usable' -f [math]::Round($usable / 1GB, 1)) ([math]::Ceiling($usable / 1GB) -ge 4)
}

# --- System disk: 64 GB, as disks are sold. A disk sold as 64 GB holds a little less than 60 GB as Windows counts,
#     so the line is drawn at 57.
$systemDrive = "$($os.SystemDrive)"
$diskBytes = 0
$diskLabel = ''
$storageDisks = @()
$storageSeconds = 90
$storageSilent = $false
try {
    $storage = 'root\Microsoft\Windows\Storage'
    $storageDisks = @(Invoke-Question 'Get-CimInstance' @{ Namespace = $storage; ClassName = 'MSFT_Disk'; ErrorAction = 'Stop' } $storageSeconds)
    $storageSilent = $script:NoAnswer
    if (-not $storageSilent) {
        $partitions = @(Invoke-Question 'Get-CimInstance' @{ Namespace = $storage; ClassName = 'MSFT_Partition'; ErrorAction = 'Stop' } $storageSeconds)
        $storageSilent = $script:NoAnswer
        $partition = @($partitions | Where-Object { "$($_.DriveLetter)" -eq $systemDrive.Substring(0, 1) }) | Select-Object -First 1
        $disk = @($storageDisks | Where-Object { $null -ne $partition -and $_.Number -eq $partition.DiskNumber }) | Select-Object -First 1
        if ($null -ne $disk) {
            $diskBytes = [double]$disk.Size
            $diskLabel = 'disk {0}, {1}' -f $disk.Number, (("$($disk.FriendlyName)" -replace '\s+', ' ').Trim())
        }
    }
} catch {
    $diskBytes = 0
}
if ($diskBytes -le 0 -and -not $storageSilent) {
    # A system volume that is not a plain partition: the volume's own size is the nearest figure.
    $volume = Get-CimInstance -ClassName Win32_LogicalDisk -Filter ("DeviceID = '{0}'" -f $systemDrive) -ErrorAction SilentlyContinue
    if ($null -ne $volume -and $volume.Size) {
        $diskBytes = [double]$volume.Size
        $diskLabel = 'the size of volume {0}; its disk could not be asked' -f $systemDrive
    }
}
if ($storageSilent) {
    Add-Requirement 'System disk' '64 GB' ('Windows'' storage service did not answer in {0} seconds' -f $storageSeconds) $null
} elseif ($diskBytes -le 0) {
    Add-Requirement 'System disk' '64 GB' 'not reported' $null
} else {
    $soldAs = if ($diskBytes -lt 64GB -and $diskBytes -ge 57GB) { ', sold as 64 GB' } else { '' }
    Add-Requirement 'System disk' '64 GB' ('{0} GB ({1}{2})' -f [math]::Round($diskBytes / 1GB, 1), $diskLabel, $soldAs) ($diskBytes -ge 57GB)
}

# --- Firmware: UEFI. Windows puts the answer in its environment; where it is missing, the layout of the system disk
#     tells (Windows starts from a GPT disk only with UEFI).
$firmware = $null
switch ("$env:firmware_type") {
    'UEFI' { $firmware = 'UEFI' }
    'Legacy' { $firmware = 'legacy BIOS' }
    default {
        # The partition style is a number: 1 is MBR, 2 is GPT.
        $systemDisk = @($storageDisks | Where-Object { $_.IsSystem }) | Select-Object -First 1
        if ($null -ne $systemDisk) {
            if ([int]$systemDisk.PartitionStyle -eq 2) { $firmware = 'UEFI' } elseif ([int]$systemDisk.PartitionStyle -eq 1) { $firmware = 'legacy BIOS' }
        }
    }
}

# --- Secure Boot: the computer must be able to do it; it need not be on. Asked before the firmware is judged, because a
#     computer that answers this question at all has UEFI.
$secureBoot = $null
if ($firmware -ne 'legacy BIOS') {
    try {
        $secureBoot = if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'on' } else { 'supported, and turned off' }
    } catch [System.PlatformNotSupportedException] {
        $secureBoot = 'not supported by this firmware'
    } catch {
        $state = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue
        if ($null -ne $state -and $null -ne $state.UEFISecureBootEnabled) {
            $secureBoot = if ($state.UEFISecureBootEnabled -eq 1) { 'on' } else { 'supported, and turned off' }
        }
    }
}
if ($null -eq $firmware -and ($secureBoot -eq 'on' -or $secureBoot -eq 'supported, and turned off')) { $firmware = 'UEFI' }

if ($null -eq $firmware) {
    Add-Requirement 'Firmware' 'UEFI' 'not reported' $null
} else {
    Add-Requirement 'Firmware' 'UEFI' $firmware ($firmware -eq 'UEFI')
}
if ($firmware -eq 'legacy BIOS') {
    Add-Requirement 'Secure Boot' 'supported' 'not available (legacy BIOS)' $false
} elseif ($null -eq $secureBoot) {
    Add-Requirement 'Secure Boot' 'supported' 'not reported' $null
} else {
    Add-Requirement 'Secure Boot' 'supported' $secureBoot ($secureBoot -ne 'not supported by this firmware')
}

# --- TPM: version 2.0, enabled. Only its presence, state and version are read.
$tpm = $null
try {
    $tpm = @(Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop) | Select-Object -First 1
} catch {
    $tpm = $null
}
if ($null -eq $tpm) {
    Add-Requirement 'TPM' 'version 2.0, enabled' 'none found (it may be turned off in the firmware setup)' $false
} else {
    $specification = ("$($tpm.SpecVersion)" -split ',')[0].Trim()
    $major = 0
    [void][int]::TryParse(($specification -split '\.')[0], [ref]$major)
    $enabled = [bool]$tpm.IsEnabled_InitialValue
    $has = 'version {0}, {1}' -f $(if ($major -gt 0) { $specification } else { 'not reported' }), $(if ($enabled) { 'enabled' } else { 'not enabled' })
    Add-Requirement 'TPM' 'version 2.0, enabled' $has ($major -ge 2 -and $enabled)
}

Write-Output '== Windows 11 hardware requirements =='
Write-Table $script:Rows
Write-Output ''
Write-Output ('Processor: {0}' -f $processorName)
Write-Output 'Not judged: whether Microsoft lists this processor model as supported for Windows 11, the graphics adapter and the display.'
$build = 0
[void][int]::TryParse("$($os.BuildNumber)", [ref]$build)
if ($os.ProductType -ne 1) {
    Write-Output ('This computer runs {0}: Windows 11 is not an upgrade for a server; the table says what the hardware could do.' -f $os.Caption)
} elseif ($build -ge 22000) {
    Write-Output ('This computer runs Windows 11 already ({0}, build {1}).' -f $os.Caption, $build)
} else {
    Write-Output ('This computer runs {0} (build {1}).' -f $os.Caption, $build)
}
if (-not [Environment]::Is64BitOperatingSystem) {
    Write-Output 'This Windows is 32-bit: Windows 11 cannot be installed over it as an upgrade, only as a new installation.'
}
Write-Output ''

$notMet = @($script:Rows | Where-Object { $_.Met -ne 'yes' })
if ($notMet.Count -gt 0) {
    $list = @($notMet | ForEach-Object { '{0}: {1}' -f $_.Requirement, $_.'This computer' }) -join '; '
    Write-Output ('Result: not ready for Windows 11: requirements not met or not known: {0} of {1}: {2}. The processor model is not judged.' -f $notMet.Count, $script:Rows.Count, $list)
    exit 1
}
Write-Output ('Result: all {0} hardware requirements checked for Windows 11 are met. The processor model is not judged: {1}.' -f $script:Rows.Count, $processorName)
exit 0
