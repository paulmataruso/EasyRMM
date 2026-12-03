<#
.SYNOPSIS
Optimizes a volume the way that fits its drive: a retrim on solid-state and thin-provisioned drives, a defragmentation on hard disks.

.DESCRIPTION
EasyRMM built-in script win.disk.optimize-volume. Changes the computer: on a solid-state or thin-provisioned drive
Windows is told again which space is free (retrim); on a hard disk the files are put together (defragmentation).
No file's content changes, nothing else is touched and no restart is needed. With -WhatIf it only says what it
would do.
Exit code 0: the volume was optimized (or would be), or its drive takes no optimization. Exit code 1: there is no
such volume, Windows refused, or Windows' storage service did not answer.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidatePattern('^[A-Za-z]:?$')]
    [string]$DriveLetter = 'C'
)

$ErrorActionPreference = 'Stop'
if ($WhatIfPreference) {
    # Loading a module is not a change: without this, -WhatIf would also speak for every alias the module sets.
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    Import-Module -Name Storage -ErrorAction SilentlyContinue
    $WhatIfPreference = $true
}
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    return '{0:N0} MB' -f ($Bytes / 1MB)
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

$letter = $DriveLetter.Substring(0, 1).ToUpperInvariant()
$drive = $letter + ':'

if (-not (Get-Command -Name Optimize-Volume -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: this Windows has no Storage cmdlets, so the volume cannot be optimized from here.'
    exit 1
}
# The answers of the storage service come from another thread as they are; the module's names for their values
# (Fixed, SSD, Thin) are read here.
Import-Module -Name Storage -ErrorAction SilentlyContinue

# Windows' storage service is asked on a second thread, and waited for no longer than this many seconds. A service
# that has stopped answering (it can, after a disk was pulled out while in use) would otherwise hold the script
# until its run time is up: the time limit that CIM itself offers does not apply to questions asked on the same
# computer. That thread does not know of -WhatIf, which is right for questions; the change itself is asked for
# only after ShouldProcess has said yes.
$storageSeconds = 90
# The optimization itself may take hours on a large hard disk, but not longer than the script may run.
$optimizeSeconds = 13800
$script:StorageRunspace = $null

# Asks one question, a cmdlet with its parameters, and returns the answer, or says that none came in time.
function Invoke-StorageQuery {
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $storageSeconds)
    $answer = [pscustomobject]@{ Silent = $false; Items = @(); Messages = @(); Failure = ''; ErrorId = '' }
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
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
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
        # The cmdlet's own error, where there is one, says what kind it is ("StorageWMI 1,Optimize-Volume").
        $record = $_.Exception.InnerException.ErrorRecord
        if ($record) {
            $answer.ErrorId = [string]$record.FullyQualifiedErrorId
            if ($record.Exception) { $answer.Failure = (([string]$record.Exception.Message) -split "\r?\n")[0].Trim() }
        }
    } finally {
        # What the cmdlet said along the way (with -Verbose) is kept either way.
        $answer.Messages = @($shell.Streams.Verbose | ForEach-Object { [string]$_.Message })
        $shell.Dispose()
    }
    return $answer
}

$noAnswer = "Result: Windows' storage service did not answer within {0} seconds, so volume {1} was not optimized. It usually answers again after the computer is restarted." -f $storageSeconds, $drive

$asked = Invoke-StorageQuery 'Get-Volume' @{ DriveLetter = $letter }
if ($asked.Silent) {
    Write-Output $noAnswer
    exit 1
}
$volume = $asked.Items | Select-Object -First 1
if (-not $volume) {
    if ($asked.Failure -and $asked.ErrorId -notlike '*NotFound*') {
        Write-Output ('Result: volume {0} was not optimized: {1}' -f $drive, $asked.Failure)
    } else {
        Write-Output ('Result: this computer has no volume with the drive letter {0}.' -f $letter)
    }
    exit 1
}
if ([string]$volume.DriveType -ne 'Fixed') {
    Write-Output ('Result: {0} is not a fixed disk volume ({1}); nothing was done.' -f $drive, $volume.DriveType)
    exit 1
}

# What lies under the volume decides what is good for it. A volume that is not on one plain disk (a storage space,
# a dynamic disk) has no answer here: Windows itself knows what fits it.
$media = ''
$provisioning = ''
$model = ''
$asked = Invoke-StorageQuery 'Get-Partition' @{ DriveLetter = $letter }
if ($asked.Silent) {
    Write-Output $noAnswer
    exit 1
}
$partition = $asked.Items | Select-Object -First 1
if ($partition) {
    $asked = Invoke-StorageQuery 'Get-Disk' @{ Number = $partition.DiskNumber }
    if ($asked.Silent) {
        Write-Output $noAnswer
        exit 1
    }
    $disk = $asked.Items | Select-Object -First 1
    if ($disk) {
        $provisioning = [string]$disk.ProvisioningType
        $model = ([string]$disk.FriendlyName).Trim()
        $asked = Invoke-StorageQuery 'Get-PhysicalDisk'
        if ($asked.Silent) {
            Write-Output $noAnswer
            exit 1
        }
        $behind = @($asked.Items | Where-Object { [string]$_.DeviceId -eq [string]$disk.Number }) | Select-Object -First 1
        if ($behind) { $media = [string]$behind.MediaType }
    }
}

if ($media -in 'SSD', 'SCM') {
    $operation = 'ReTrim'
    $kind = 'a solid-state drive'
} elseif ($provisioning -eq 'Thin') {
    # Windows would also want to move data together on such a disk, which it cannot on every one; the retrim is what
    # gives the space back to the storage behind it.
    $operation = 'ReTrim'
    $kind = 'a thin-provisioned disk'
} elseif ($media -eq 'HDD') {
    $operation = 'Defrag'
    $kind = 'a hard disk'
} else {
    $operation = ''
    $kind = 'a drive whose kind Windows does not tell (a virtual disk, a RAID volume or a storage space)'
}
$doing = switch ($operation) {
    'ReTrim' { 'a retrim' }
    'Defrag' { 'a defragmentation' }
    default { 'the optimization Windows itself chooses for such a drive' }
}
$meaning = switch ($operation) {
    'ReTrim' { 'Windows tells the drive again which space is free, so that the drive can reuse it.' }
    'Defrag' { 'The pieces of each file are put together, which a hard disk reads faster. It can take hours.' }
    default { 'Windows knows what the drive is made of and does what fits it.' }
}

Write-Output ('== Volume {0} ==' -f $drive)
Write-Pair 'File system' $volume.FileSystem
Write-Pair 'Size' ('{0}, {1} free' -f (Format-Size $volume.Size), (Format-Size $volume.SizeRemaining))
Write-Pair 'Disk' $(if ($model) { $model } else { 'not one plain disk' })
Write-Pair 'Media type' $(if ($media) { $media } else { 'not known' })
Write-Pair 'Provisioning' $(if ($provisioning) { $provisioning } else { 'not known' })
Write-Pair 'It is' $kind
Write-Pair 'What fits' ('{0}. {1}' -f $doing, $meaning)
Write-Output ''

if ($operation -eq 'ReTrim' -and [string]$volume.FileSystem -notin 'NTFS', 'ReFS') {
    Write-Output ('Result: nothing was done to volume {0}, because Windows retrims only NTFS and ReFS volumes, and this one is {1}.' -f $drive, $volume.FileSystem)
    exit 0
}

if (-not $PSCmdlet.ShouldProcess(('volume {0}' -f $drive), ('optimize with {0}' -f $doing))) {
    Write-Output ('Result: nothing was changed (dry run). Volume {0} is on {1} and would get {2}.' -f $drive, $kind, $doing)
    exit 0
}

$arguments = @{ DriveLetter = $letter; Verbose = $true }
if ($operation) { $arguments[$operation] = $true }
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$asked = Invoke-StorageQuery 'Optimize-Volume' $arguments $optimizeSeconds
$seconds = [math]::Round($clock.Elapsed.TotalSeconds)
if ($asked.Silent) {
    Write-Output ("Result: Windows' storage service did not answer: the optimization of volume {0} did not end within {1} minutes. It was left, and Windows may still be at it." -f $drive, [math]::Ceiling($seconds / 60))
    exit 1
}
$failure = $asked.Failure
# As "StorageWMI 1,Optimize-Volume": the number is Windows' own code for what went wrong.
$failureId = ([string]$asked.ErrorId -split ',')[0]
# Windows tells what it did in its verbose messages, in the computer's language: several lines to a message, set
# in with tabs.
$report = @($asked.Messages | ForEach-Object { "$_" -split "\r?\n" } | ForEach-Object { ($_ -replace "`t", '  ').TrimEnd() })

Write-Output '== What Windows reported =='
# Without the lines that only count the percent done ("Retrim:  40% complete...").
$lines = @($report | Where-Object { $_ -and $_ -notmatch ':\s+\d+\s?%' })
if ($lines.Count -gt 0) { $lines | ForEach-Object { Write-Output $_ } } else { Write-Output '(nothing)' }
if ($failure) { Write-Output ('Windows refused: {0} ({1})' -f $failure, $failureId) }
Write-Output ''

if ($failureId -eq 'StorageWMI 1' -and $operation -eq 'ReTrim') {
    # "Not supported": a drive that takes no retrim (a virtual disk without it, an early solid-state drive).
    # There is then nothing to do for it, which is no failure.
    Write-Output ('Result: nothing was done to volume {0}, because its drive ({1}) does not take {2}; nothing else would do it good.' -f $drive, $kind, $doing)
    exit 0
}
if ($failure) {
    Write-Output ('Result: volume {0} was not optimized. Windows refused after {1} seconds: {2}' -f $drive, $seconds, $failure)
    exit 1
}
Write-Output ('Result: volume {0} is on {1} and got {2}, in {3} seconds.' -f $drive, $kind, $doing, $seconds)
exit 0
