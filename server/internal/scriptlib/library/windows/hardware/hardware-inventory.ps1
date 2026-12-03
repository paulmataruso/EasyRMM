<#
.SYNOPSIS
Lists the computer's hardware: system, board, firmware, processors, memory, graphics adapters, disks and network adapters.

.DESCRIPTION
EasyRMM built-in script win.hardware.inventory. Read-only.
What the hardware does not tell Windows is said to be not reported; a virtual machine reports little.
Exit code 0 always, unless Windows cannot be asked about the computer at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

function Format-Reported {
    # What the maker wrote into the firmware, or "not reported" when it is empty or one of the fillers makers leave there.
    param($Value)
    $text = ("$Value" -replace '[\x00-\x1f]', ' ').Trim()
    $fillers = '^(to be filled by o\.?e\.?m\.?|default string|system (product name|manufacturer|serial number|version)|base board serial number|chassis serial number|not (specified|applicable|available)|none|n/?a|unknown|invalid|oem|empty|0+|x+|\.+|-+|123456789)$'
    if ($text -eq '' -or $text -match $fillers) { return 'not reported' }
    $text
}

function Get-Instance {
    # The instances of a CIM class, or nothing where the class is missing or does not answer.
    param([string]$ClassName, [string]$Filter = '')
    try {
        if ($Filter -ne '') { return @(Get-CimInstance -ClassName $ClassName -Filter $Filter -ErrorAction Stop) }
        return @(Get-CimInstance -ClassName $ClassName -ErrorAction Stop)
    } catch {
        return @()
    }
}

function Invoke-Question {
    # Runs one command, by its name and parameters, on a second thread and waits for it no longer than the limit.
    # Windows' storage service can stop answering when a disk does; the inventory must not wait for it for ever.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question ends with the script.
    param([string]$Command, [hashtable]$Parameters, [int]$Seconds)
    $script:NoAnswer = $false
    $shell = [powershell]::Create()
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

$system = Get-CimInstance -ClassName Win32_ComputerSystem
$product = @(Get-Instance 'Win32_ComputerSystemProduct')
$enclosure = @(Get-Instance 'Win32_SystemEnclosure')
$board = @(Get-Instance 'Win32_BaseBoard')
$bios = @(Get-Instance 'Win32_BIOS')

# --- System
$chassisNames = @{
    1 = 'other'; 2 = 'unknown'; 3 = 'desktop'; 4 = 'low-profile desktop'; 5 = 'pizza box'; 6 = 'mini tower'; 7 = 'tower'; 8 = 'portable'
    9 = 'laptop'; 10 = 'notebook'; 11 = 'hand-held'; 12 = 'docking station'; 13 = 'all-in-one'; 14 = 'sub-notebook'; 15 = 'space-saving'
    16 = 'lunch box'; 17 = 'main server chassis'; 18 = 'expansion chassis'; 19 = 'sub-chassis'; 20 = 'bus expansion chassis'
    21 = 'peripheral chassis'; 22 = 'RAID chassis'; 23 = 'rack-mount chassis'; 24 = 'sealed-case PC'; 25 = 'multi-system chassis'
    26 = 'CompactPCI'; 27 = 'AdvancedTCA'; 28 = 'blade'; 29 = 'blade enclosure'; 30 = 'tablet'; 31 = 'convertible'; 32 = 'detachable'
    33 = 'IoT gateway'; 34 = 'embedded PC'; 35 = 'mini PC'; 36 = 'stick PC'
}
$chassis = 'not reported'
if ($enclosure.Count -gt 0) {
    $types = @($enclosure[0].ChassisTypes | Where-Object { $null -ne $_ } | ForEach-Object {
            $number = [int]$_
            if ($chassisNames.ContainsKey($number)) { '{0} (type {1})' -f $chassisNames[$number], $number } else { 'type {0}' -f $number }
        })
    if ($types.Count -gt 0) { $chassis = $types -join ', ' }
}
# A virtual machine names its hypervisor as its maker or model.
$signs = '{0} {1} {2}' -f $system.Manufacturer, $system.Model, $(if ($bios.Count -gt 0) { $bios[0].Manufacturer + ' ' + $bios[0].SMBIOSBIOSVersion } else { '' })
$virtual = 'no sign of one'
$hypervisors = [ordered]@{
    'VMware' = 'VMware'; 'VirtualBox|innotek' = 'VirtualBox'; 'Virtual Machine' = 'Hyper-V'; 'QEMU|Standard PC|KVM|Bochs' = 'QEMU/KVM'
    'Xen|HVM domU' = 'Xen'; 'Parallels' = 'Parallels'; 'Amazon EC2' = 'Amazon EC2'; 'Google Compute Engine' = 'Google Compute Engine'
    'OpenStack' = 'OpenStack'; 'Nutanix' = 'Nutanix AHV'; 'BHYVE' = 'bhyve'
}
foreach ($pattern in $hypervisors.Keys) {
    if ($signs -match $pattern) { $virtual = 'yes ({0})' -f $hypervisors[$pattern]; break }
}
$serial = if ($bios.Count -gt 0) { Format-Reported $bios[0].SerialNumber } else { 'not reported' }

Write-Output '== System =='
Write-Pair 'Maker' (Format-Reported $system.Manufacturer)
Write-Pair 'Model' (Format-Reported $system.Model)
Write-Pair 'Serial number' $serial
Write-Pair 'Asset tag' $(if ($enclosure.Count -gt 0) { Format-Reported $enclosure[0].SMBIOSAssetTag } else { 'not reported' })
Write-Pair 'System ID (UUID)' $(if ($product.Count -gt 0) { Format-Reported $product[0].UUID } else { 'not reported' })
Write-Pair 'Chassis' $chassis
Write-Pair 'Virtual machine' $virtual
Write-Output ''

# --- Board
Write-Output '== Board =='
if ($board.Count -eq 0) {
    Write-Output 'Not reported.'
} else {
    Write-Pair 'Maker' (Format-Reported $board[0].Manufacturer)
    Write-Pair 'Product' (Format-Reported $board[0].Product)
    Write-Pair 'Version' (Format-Reported $board[0].Version)
    Write-Pair 'Serial number' (Format-Reported $board[0].SerialNumber)
}
Write-Output ''

# --- Firmware
Write-Output '== Firmware (BIOS or UEFI) =='
if ($bios.Count -eq 0) {
    Write-Output 'Not reported.'
} else {
    Write-Pair 'Maker' (Format-Reported $bios[0].Manufacturer)
    Write-Pair 'Version' (Format-Reported $bios[0].SMBIOSBIOSVersion)
    Write-Pair 'Date' $(if ($null -ne $bios[0].ReleaseDate) { $bios[0].ReleaseDate.ToString('yyyy-MM-dd') } else { 'not reported' })
    Write-Pair 'SMBIOS version' ('{0}.{1}' -f $bios[0].SMBIOSMajorVersion, $bios[0].SMBIOSMinorVersion)
}
Write-Output ''

# --- Processors
$processors = @(Get-Instance 'Win32_Processor')
Write-Output '== Processors =='
if ($processors.Count -eq 0) {
    Write-Output 'Not reported.'
} else {
    Write-Table ($processors | ForEach-Object {
            [pscustomobject]@{
                Socket    = Format-Reported $_.SocketDesignation
                Name      = ("$($_.Name)" -replace '\s+', ' ').Trim()
                Cores     = $_.NumberOfCores
                Logical   = $_.NumberOfLogicalProcessors
                'Max MHz' = $_.MaxClockSpeed
            }
        })
}
Write-Output ''

# --- Memory
$modules = @(Get-Instance 'Win32_PhysicalMemory')
$moduleBytes = ($modules | Measure-Object -Property Capacity -Sum).Sum
$installedGb = if ($moduleBytes -gt 0) { [math]::Round($moduleBytes / 1GB, 1) } else { [math]::Round($system.TotalPhysicalMemory / 1GB, 1) }
Write-Output '== Memory =='
Write-Pair 'Installed' ('{0} GB' -f $installedGb)
Write-Pair 'Usable by Windows' ('{0} GB' -f [math]::Round($system.TotalPhysicalMemory / 1GB, 1))
Write-Pair 'Modules' $(if ($modules.Count -gt 0) { '{0} (see "Memory modules" for each)' -f $modules.Count } else { 'not reported' })
Write-Output ''

# --- Graphics adapters
# The adapter that Remote Desktop adds while somebody is connected is not hardware.
$adapters = @(Get-Instance 'Win32_VideoController' | Where-Object { "$($_.PNPDeviceID)" -notmatch '^SWD\\REMOTEDISPLAYENUM' })
Write-Output '== Graphics adapters =='
if ($adapters.Count -eq 0) {
    Write-Output 'None reported.'
} else {
    Write-Table ($adapters | ForEach-Object {
            # The memory is reported in a 32-bit number, which ends at 4 GB.
            $memory = if (-not $_.AdapterRAM) { 'not reported' } elseif ($_.AdapterRAM -ge 4095MB) { '4 GB or more' } else { '{0} MB' -f [math]::Round($_.AdapterRAM / 1MB) }
            $resolution = if ($_.CurrentHorizontalResolution) { '{0} x {1}' -f $_.CurrentHorizontalResolution, $_.CurrentVerticalResolution } else { 'no display' }
            [pscustomobject]@{
                Name             = Format-Reported $_.Name
                'Driver version' = Format-Reported $_.DriverVersion
                'Driver date'    = if ($null -ne $_.DriverDate) { $_.DriverDate.ToString('yyyy-MM-dd') } else { 'not reported' }
                Memory           = $memory
                Resolution       = $resolution
            }
        })
}
Write-Output ''

# --- Disks
Write-Output '== Disks =='
# Windows' storage service answers in numbers: these are the words for the bus and the kind of a disk.
$busNames = @{
    1 = 'SCSI'; 2 = 'ATAPI'; 3 = 'ATA'; 4 = 'IEEE 1394'; 5 = 'SSA'; 6 = 'Fibre Channel'; 7 = 'USB'; 8 = 'RAID'; 9 = 'iSCSI'; 10 = 'SAS'
    11 = 'SATA'; 12 = 'SD'; 13 = 'MMC'; 14 = 'virtual'; 16 = 'Storage Spaces'; 17 = 'NVMe'; 19 = 'UFS'
}
$kindNames = @{ 3 = 'hard disk'; 4 = 'SSD'; 5 = 'storage-class memory' }
$storageSeconds = 90
$storageDisks = @()
$storageNote = ''
try {
    $storageDisks = @(Invoke-Question 'Get-CimInstance' @{ Namespace = 'root\Microsoft\Windows\Storage'; ClassName = 'MSFT_PhysicalDisk'; ErrorAction = 'Stop' } $storageSeconds)
    if ($script:NoAnswer) { $storageNote = 'Windows'' storage service did not answer in {0} seconds: a disk may have stopped responding.' -f $storageSeconds }
} catch {
    $storageDisks = @()
}
# A mounted disk image (bus type 15, a virtual disk in a file) is not hardware.
$disks = @($storageDisks | Where-Object { [int]$_.BusType -ne 15 } |
        Sort-Object -Property { "$($_.DeviceId)".PadLeft(6, '0') } | ForEach-Object {
        $bus = [int]$_.BusType
        $kind = [int]$_.MediaType
        [pscustomobject]@{
            Number    = $_.DeviceId
            Model     = Format-Reported $_.FriendlyName
            Serial    = Format-Reported $_.SerialNumber
            'Size GB' = [math]::Round($_.Size / 1GB, 1)
            Bus       = if ($busNames.ContainsKey($bus)) { $busNames[$bus] } else { 'not reported' }
            Kind      = if ($kindNames.ContainsKey($kind)) { $kindNames[$kind] } else { 'not reported' }
        }
    })
if ($disks.Count -eq 0 -and $storageNote -eq '') {
    # Where the storage service has no answer to give, the older class still lists the drives.
    $disks = @(Get-Instance 'Win32_DiskDrive' | Sort-Object -Property Index | ForEach-Object {
            [pscustomobject]@{
                Number    = $_.Index
                Model     = Format-Reported $_.Model
                Serial    = Format-Reported $_.SerialNumber
                'Size GB' = [math]::Round($_.Size / 1GB, 1)
                Bus       = Format-Reported $_.InterfaceType
                Kind      = 'not reported'
            }
        })
}
if ($storageNote -ne '') {
    Write-Output ('Not listed: {0}' -f $storageNote)
} elseif ($disks.Count -eq 0) {
    Write-Output 'None reported.'
} else {
    Write-Table $disks
}
Write-Output ''

# --- Physical network adapters
Write-Output '== Network adapters (hardware, not virtual ones) =='
$network = @()
try {
    $network = @(Get-NetAdapter -Physical -ErrorAction Stop | Sort-Object -Property Name | ForEach-Object {
            [pscustomobject]@{
                Name    = $_.Name
                Adapter = $_.InterfaceDescription
                MAC     = Format-Reported $_.MacAddress
                Speed   = if ("$($_.Status)" -eq 'Up') { "$($_.LinkSpeed)" } else { '-' }
                State   = "$($_.Status)".ToLowerInvariant()
            }
        })
} catch {
    $network = @(Get-Instance 'Win32_NetworkAdapter' 'PhysicalAdapter = True' | Sort-Object -Property NetConnectionID | ForEach-Object {
            [pscustomobject]@{
                Name    = $_.NetConnectionID
                Adapter = $_.Name
                MAC     = Format-Reported $_.MACAddress
                Speed   = if ($_.NetEnabled -and $_.Speed) { '{0} Mbps' -f [math]::Round($_.Speed / 1000000) } else { '-' }
                State   = if ($_.NetEnabled) { 'up' } else { 'not connected or disabled' }
            }
        })
}
if ($network.Count -eq 0) { Write-Output 'None reported.' } else { Write-Table $network }
Write-Output ''

$cores = ($processors | Measure-Object -Property NumberOfCores -Sum).Sum
$kindOfComputer = if ($virtual -ne 'no sign of one') { 'virtual machine' } else { $chassis -replace ' \(type \d+\)', '' }
$named = @(@((Format-Reported $system.Manufacturer), (Format-Reported $system.Model)) | Where-Object { $_ -ne 'not reported' }) -join ' '
if ($named -eq '') { $named = 'maker and model not reported' }
$diskCount = if ($storageNote -ne '') { 'not known (no answer)' } else { $disks.Count }
Write-Output ('Result: {0} ({1}), serial number {2}; processors: {3}, cores: {4}; memory: {5} GB; disks: {6}; network adapters: {7}.' -f
    $named, $kindOfComputer, $serial, $processors.Count, $cores, $installedGb, $diskCount, $network.Count)
exit 0
