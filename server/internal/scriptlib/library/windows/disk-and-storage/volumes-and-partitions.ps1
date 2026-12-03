<#
.SYNOPSIS
Lists the computer's disks, the partitions on them and its volumes, with size, type, free space and health.

.DESCRIPTION
EasyRMM built-in script win.disk.volumes-and-partitions. Read-only.
Exit code 0: the disks were listed; what is not healthy is named in the result. Exit code 1: Windows' storage service
did not answer.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N0} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f [math]::Ceiling($Bytes / 1KB)
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A drive letter as C:, or nothing where the partition or volume has none (Windows then gives a character 0).
function Get-DriveName {
    param($Letter)
    if ($null -eq $Letter) { return '' }
    $code = [int][char]$Letter
    if ($code -eq 0) { return '' }
    return [string][char]$code + ':'
}

$problems = New-Object 'System.Collections.Generic.List[string]'

# Windows' storage service is asked on a second thread, and waited for no longer than this many seconds. A service
# that has stopped answering (it can, after a disk was pulled out while in use) would otherwise hold the script
# until its run time is up: the time limit that CIM itself offers does not apply to questions asked on the same
# computer.
$storageSeconds = 90
$script:StorageRunspace = $null

# Asks one question, a cmdlet with its parameters, and returns the answer, or says that none came in time.
function Invoke-StorageQuery {
    param([string]$Command, [hashtable]$Parameters = @{})
    $answer = [pscustomobject]@{ Silent = $false; Items = @(); Failure = '' }
    if ($null -eq $script:StorageRunspace) {
        $script:StorageRunspace = [runspacefactory]::CreateRunspace()
        $script:StorageRunspace.Open()
    }
    $shell = [powershell]::Create()
    $shell.Runspace = $script:StorageRunspace
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $storageSeconds)) {
        # The question is left where it hangs; it ends with the script.
        $answer.Silent = $true
        return $answer
    }
    try {
        $answer.Items = @($shell.EndInvoke($pending))
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $answer.Failure = (([string]$inner.Message) -split "\r?\n")[0].Trim()
    } finally {
        $shell.Dispose()
    }
    return $answer
}

$noAnswer = "Result: Windows' storage service did not answer within {0} seconds, so the disks could not be listed. It usually answers again after the computer is restarted." -f $storageSeconds

# The Storage cmdlets know partition styles, media types and health. Where they are missing or fail, the older
# Win32 classes still list the disks.
$disks = $null
if (Get-Command -Name Get-Disk -ErrorAction SilentlyContinue) {
    # The answers come from the other thread as they are; the module's names for their values (Healthy, GPT, SSD)
    # are read here.
    Import-Module -Name Storage -ErrorAction SilentlyContinue
    $asked = Invoke-StorageQuery 'Get-Disk'
    if ($asked.Silent) {
        Write-Output $noAnswer
        exit 1
    }
    if (-not $asked.Failure) { $disks = @($asked.Items | Sort-Object -Property Number) }
}

if ($null -ne $disks) {
    $physical = @()
    $partitions = @()
    $volumes = @()
    foreach ($command in 'Get-PhysicalDisk', 'Get-Partition', 'Get-Volume') {
        $asked = Invoke-StorageQuery $command
        if ($asked.Silent) {
            Write-Output $noAnswer
            exit 1
        }
        if ($asked.Failure) { continue }
        switch ($command) {
            'Get-PhysicalDisk' { $physical = @($asked.Items) }
            'Get-Partition' { $partitions = @($asked.Items | Sort-Object -Property DiskNumber, PartitionNumber) }
            'Get-Volume' { $volumes = @($asked.Items | Where-Object { $_.DriveType -in 'Fixed', 'Removable' -and $_.Size -gt 0 }) }
        }
    }

    Write-Output '== Disks =='
    if ($disks.Count -eq 0) { Write-Output 'None.' }
    $matched = New-Object 'System.Collections.Generic.HashSet[string]'
    $rows = @(foreach ($disk in $disks) {
            $behind = @($physical | Where-Object { [string]$_.DeviceId -eq [string]$disk.Number }) | Select-Object -First 1
            $media = ''
            $health = [string]$disk.HealthStatus
            if ($behind) {
                [void]$matched.Add([string]$behind.DeviceId)
                $media = [string]$behind.MediaType
                if ([string]$behind.HealthStatus -ne $health) { $health = '{0} (hardware: {1})' -f $health, $behind.HealthStatus }
            }
            $status = [string]$disk.OperationalStatus
            if ($disk.IsReadOnly) { $status += ', read-only' }
            if ($health -ne 'Healthy') { $problems.Add(('disk {0} is {1}' -f $disk.Number, $health)) }
            if ($disk.IsOffline) { $problems.Add(('disk {0} is offline' -f $disk.Number)) }
            [pscustomobject]@{
                Disk   = $disk.Number
                Size   = Format-Size $disk.Size
                Style  = [string]$disk.PartitionStyle
                Bus    = [string]$disk.BusType
                Media  = $media
                Health = $health
                Status = $status
                Model  = ([string]$disk.FriendlyName).Trim()
            }
        })
    if ($rows.Count -gt 0) { Write-Table $rows }
    Write-Output ''

    # A disk that belongs to a storage pool is not a disk Windows puts partitions on, and is only listed here.
    $pooled = @($physical | Where-Object { -not $matched.Contains([string]$_.DeviceId) })
    if ($pooled.Count -gt 0) {
        Write-Output '== Physical disks behind storage pools =='
        $rows = @(foreach ($one in ($pooled | Sort-Object -Property DeviceId)) {
                if ([string]$one.HealthStatus -ne 'Healthy') { $problems.Add(('physical disk {0} is {1}' -f $one.DeviceId, $one.HealthStatus)) }
                [pscustomobject]@{
                    Id     = [string]$one.DeviceId
                    Size   = Format-Size $one.Size
                    Bus    = [string]$one.BusType
                    Media  = [string]$one.MediaType
                    Health = [string]$one.HealthStatus
                    Status = [string]$one.OperationalStatus
                    Usage  = [string]$one.Usage
                    Model  = ([string]$one.FriendlyName).Trim()
                }
            })
        Write-Table $rows
        Write-Output ''
    }

    Write-Output '== Partitions =='
    # Where each volume lies, to say so in the volume list: its path is one of its partition's.
    $placeOf = @{}
    $rows = @(foreach ($partition in $partitions) {
            foreach ($path in @($partition.AccessPaths)) { if ($path) { $placeOf[[string]$path] = '{0}/{1}' -f $partition.DiskNumber, $partition.PartitionNumber } }
            $notes = @()
            if ($partition.IsSystem) { $notes += 'starts the computer' }
            if ($partition.IsBoot) { $notes += 'Windows' }
            if ($partition.IsActive) { $notes += 'active' }
            [pscustomobject]@{
                Disk      = $partition.DiskNumber
                Partition = $partition.PartitionNumber
                Size      = Format-Size $partition.Size
                Type      = [string]$partition.Type
                Drive     = Get-DriveName $partition.DriveLetter
                Notes     = $notes -join ', '
            }
        })
    if ($rows.Count -gt 0) { Write-Table $rows } else { Write-Output 'None.' }
    Write-Output ''

    Write-Output '== Volumes =='
    # Volumes with a drive letter first, by letter; then the ones without, by where they lie.
    $rows = @(foreach ($volume in $volumes) {
            $letter = Get-DriveName $volume.DriveLetter
            $place = [string]$placeOf[[string]$volume.Path]
            $name = if ($letter) { 'volume ' + $letter } elseif ($place) { 'the volume on disk/partition ' + $place } else { 'a volume without a drive letter' }
            if ([string]$volume.HealthStatus -ne 'Healthy') { $problems.Add(('{0} is {1}' -f $name, $volume.HealthStatus)) }
            [pscustomobject]@{
                Drive         = $letter
                Label         = [string]$volume.FileSystemLabel
                'File system' = [string]$volume.FileSystem
                Kind          = [string]$volume.DriveType
                Size          = Format-Size $volume.Size
                Free          = Format-Size $volume.SizeRemaining
                'Free %'      = [math]::Round(100 * $volume.SizeRemaining / $volume.Size)
                Health        = [string]$volume.HealthStatus
                'Disk/part.'  = $place
            }
        })
    $rows = @($rows | Sort-Object -Property @{ Expression = { if ($_.Drive) { '0' + $_.Drive } else { '1' + $_.'Disk/part.' } } })
    if ($rows.Count -gt 0) { Write-Table $rows } else { Write-Output 'None.' }
    Write-Output ''
    $counts = 'disks: {0}, partitions: {1}, volumes: {2}' -f $disks.Count, $partitions.Count, $volumes.Count
} else {
    Write-Output 'The Storage cmdlets are not available on this computer: partition style, media type and health are not known.'
    Write-Output 'Partitions are numbered from 0 here, and a reserved partition is not shown.'
    Write-Output ''
    $classes = @{}
    foreach ($class in 'Win32_DiskDrive', 'Win32_DiskPartition', 'Win32_Volume', 'Win32_LogicalDiskToPartition') {
        $asked = Invoke-StorageQuery 'Get-CimInstance' @{ ClassName = $class }
        if ($asked.Silent) {
            Write-Output ('Result: Windows did not answer within {0} seconds when asked for its disks ({1}), so they could not be listed.' -f $storageSeconds, $class)
            exit 1
        }
        $classes[$class] = @($asked.Items)
    }
    $drives = @($classes['Win32_DiskDrive'] | Sort-Object -Property Index)
    $parts = @($classes['Win32_DiskPartition'] | Sort-Object -Property DiskIndex, Index)
    # Volumes with a drive letter first, by letter.
    $vols = @($classes['Win32_Volume'] | Where-Object { $_.DriveType -in 2, 3 -and $_.Capacity -gt 0 } |
            Sort-Object -Property @{ Expression = { if ($_.DriveLetter) { '0' + $_.DriveLetter } else { '1' + $_.Name } } })

    Write-Output '== Disks =='
    $rows = @(foreach ($drive in $drives) {
            # Status is OK, Degraded, Pred Fail and the like, in English on every Windows.
            if ($drive.Status -and $drive.Status -ne 'OK') { $problems.Add(('disk {0} reports {1}' -f $drive.Index, $drive.Status)) }
            [pscustomobject]@{
                Disk   = $drive.Index
                Size   = Format-Size $drive.Size
                Bus    = [string]$drive.InterfaceType
                Status = [string]$drive.Status
                Model  = ([string]$drive.Model).Trim()
            }
        })
    if ($rows.Count -gt 0) { Write-Table $rows } else { Write-Output 'None.' }
    Write-Output ''

    Write-Output '== Partitions =='
    # Which drive letter is on which partition: the link names both, as Disk #0, Partition #2 and C:.
    $letters = @{}
    foreach ($link in $classes['Win32_LogicalDiskToPartition']) {
        $letters[[string]$link.Antecedent.DeviceID] = [string]$link.Dependent.DeviceID
    }
    $rows = @(foreach ($part in $parts) {
            $notes = @()
            if ($part.BootPartition) { $notes += 'starts the computer' }
            [pscustomobject]@{
                Disk      = $part.DiskIndex
                Partition = $part.Index
                Size      = Format-Size $part.Size
                Type      = [string]$part.Type
                Drive     = [string]$letters[[string]$part.DeviceID]
                Notes     = $notes -join ', '
            }
        })
    if ($rows.Count -gt 0) { Write-Table $rows } else { Write-Output 'None.' }
    Write-Output ''

    Write-Output '== Volumes =='
    $rows = @(foreach ($vol in $vols) {
            $letter = [string]$vol.DriveLetter
            if ($vol.DirtyBitSet) { $problems.Add(('volume {0} is marked as needing a check' -f $(if ($letter) { $letter } else { $vol.Name }))) }
            [pscustomobject]@{
                Drive         = $letter
                Label         = [string]$vol.Label
                'File system' = [string]$vol.FileSystem
                Kind          = if ($vol.DriveType -eq 2) { 'Removable' } else { 'Fixed' }
                Size          = Format-Size $vol.Capacity
                Free          = Format-Size $vol.FreeSpace
                'Free %'      = [math]::Round(100 * $vol.FreeSpace / $vol.Capacity)
                'Needs check' = if ($vol.DirtyBitSet) { 'yes' } else { 'no' }
            }
        })
    if ($rows.Count -gt 0) { Write-Table $rows } else { Write-Output 'None.' }
    Write-Output ''
    $counts = 'disks: {0}, partitions: {1}, volumes: {2}' -f $drives.Count, $parts.Count, $vols.Count
}

if ($problems.Count -gt 0) {
    Write-Output ('Result: {0}. NOT healthy: {1}.' -f $counts, ($problems -join '; '))
} else {
    Write-Output ('Result: {0}. All report healthy.' -f $counts)
}
exit 0
