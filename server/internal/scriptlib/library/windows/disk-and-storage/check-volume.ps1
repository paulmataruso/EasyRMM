<#
.SYNOPSIS
Checks a volume's file system for errors with Windows' online scan, and whether the volume is marked as dirty.

.DESCRIPTION
EasyRMM built-in script win.disk.check-volume. A check: the volume stays in use, nothing is taken offline and no
restart is made. Windows' online scan repairs on the spot the little it can repair online, as NTFS does by itself;
every other error is only recorded for a later repair, and the result says what to do next.
Exit code 0: no errors remain. Exit code 1: errors remain that need a repair, the volume is marked dirty, or the scan
could not run, which includes that Windows' storage service did not answer.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]:?$')]
    [string]$DriveLetter = 'C'
)

$ErrorActionPreference = 'Stop'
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

if (-not (Get-Command -Name Repair-Volume -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: this Windows has no Storage cmdlets, so the volume cannot be scanned from here.'
    exit 1
}
# The answers of the storage service come from another thread as they are; the module's names for their values
# (Healthy, Fixed) are read here.
Import-Module -Name Storage -ErrorAction SilentlyContinue

# Windows' storage service is asked on a second thread, and waited for no longer than this many seconds. A service
# that has stopped answering (it can, after a disk was pulled out while in use) would otherwise hold the script
# until its run time is up: the time limit that CIM itself offers does not apply to questions asked on the same
# computer.
$storageSeconds = 90
# The scan itself may take long on a large volume, but not longer than the script may run.
$scanSeconds = 3000
$script:StorageRunspace = $null

# Asks one question, a cmdlet with its parameters, and returns the answer, or says that none came in time.
function Invoke-StorageQuery {
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $storageSeconds)
    $answer = [pscustomobject]@{ Silent = $false; Items = @(); Failure = ''; ErrorId = '' }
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
        # The cmdlet's own error, where there is one, says what kind it is ("...NotFound...").
        $record = $_.Exception.InnerException.ErrorRecord
        if ($record) {
            $answer.ErrorId = [string]$record.FullyQualifiedErrorId
            if ($record.Exception) { $answer.Failure = (([string]$record.Exception.Message) -split "\r?\n")[0].Trim() }
        }
    } finally {
        $shell.Dispose()
    }
    return $answer
}

$noAnswer = "Result: Windows' storage service did not answer within {0} seconds, so volume {1} could not be checked. It usually answers again after the computer is restarted." -f $storageSeconds, $drive

$asked = Invoke-StorageQuery 'Get-Volume' @{ DriveLetter = $letter }
if ($asked.Silent) {
    Write-Output $noAnswer
    exit 1
}
$volume = $asked.Items | Select-Object -First 1
if (-not $volume) {
    if ($asked.Failure -and $asked.ErrorId -notlike '*NotFound*') {
        Write-Output ('Result: volume {0} could not be checked: {1}' -f $drive, $asked.Failure)
    } else {
        Write-Output ('Result: this computer has no volume with the drive letter {0}.' -f $letter)
    }
    exit 1
}
if ([string]$volume.DriveType -notin 'Fixed', 'Removable') {
    Write-Output ('Result: {0} is not a disk volume ({1}); only fixed and removable disks are checked.' -f $drive, $volume.DriveType)
    exit 1
}

# The dirty bit: Windows sets it when the volume was not closed properly or an error was met, and checks the volume
# at the next restart.
$dirty = $null
$asked = Invoke-StorageQuery 'Get-CimInstance' @{ ClassName = 'Win32_Volume'; Filter = ("DriveLetter = '{0}'" -f $drive) }
if ($asked.Silent) {
    Write-Output $noAnswer
    exit 1
}
$win32 = $asked.Items | Select-Object -First 1
if ($win32) { $dirty = [bool]$win32.DirtyBitSet }

Write-Output ('== Volume {0} ==' -f $drive)
Write-Pair 'Label' $(if ($volume.FileSystemLabel) { $volume.FileSystemLabel } else { '(none)' })
Write-Pair 'File system' $(if ($volume.FileSystem) { $volume.FileSystem } else { 'not readable (locked or not formatted)' })
if ($volume.Size -gt 0) { Write-Pair 'Size' ('{0}, {1} free' -f (Format-Size $volume.Size), (Format-Size $volume.SizeRemaining)) }
Write-Pair 'Health' $volume.HealthStatus
Write-Pair 'Status' (@($volume.OperationalStatus) -join ', ')
Write-Pair 'Marked dirty' $(if ($null -eq $dirty) { 'not known' } elseif ($dirty) { 'YES' } else { 'no' })
Write-Output ''

$problems = New-Object 'System.Collections.Generic.List[string]'
$advice = New-Object 'System.Collections.Generic.List[string]'
if ($dirty) {
    $problems.Add('it is marked dirty')
    $advice.Add('Windows checks a dirty volume by itself at the next restart.')
}

Write-Output '== Online scan =='
$scanned = $false
if ([string]$volume.FileSystem -ne 'NTFS') {
    Write-Output ('Windows scans only NTFS volumes online; this one is {0}. Its health and dirty mark are all that can be told.' -f $(if ($volume.FileSystem) { $volume.FileSystem } else { 'not readable' }))
} else {
    # What the scan can answer, by the numbers Windows gives them. The names are Windows' own.
    $clean = 0, 4
    $repairedOnline = 1, 2, 5, 16
    $retry = 8, 10, 12
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $outcome = $null
    $failure = ''
    $attempts = 3
    for ($attempt = 1; $attempt -le $attempts; $attempt++) {
        $left = [int]($scanSeconds - $clock.Elapsed.TotalSeconds)
        $asked = Invoke-StorageQuery 'Repair-Volume' @{ DriveLetter = $letter; Scan = $true } ([math]::Max(60, $left))
        if ($asked.Silent) {
            Write-Output ('The scan did not end within {0} minutes and was left; Windows may still be at it.' -f [math]::Ceiling($clock.Elapsed.TotalMinutes))
            Write-Output ''
            Write-Output ("Result: Windows' storage service did not answer: the scan of volume {0} did not end within {1} minutes, so it is not known whether the volume has errors." -f $drive, [math]::Ceiling($clock.Elapsed.TotalMinutes))
            exit 1
        }
        $outcome = $asked.Items | Select-Object -First 1
        $failure = $asked.Failure
        # The scan works on a snapshot of the volume. A snapshot that could not be made or did not hold (a backup or
        # another scan at the same moment) is a reason to try again, not a finding.
        $disturbed = ($null -eq $outcome) -or ([int]$outcome -in $retry)
        if (-not $disturbed -or $attempt -eq $attempts) { break }
        Write-Output ('Attempt {0} did not get through ({1}). Trying again in 30 seconds.' -f $attempt, $(if ($null -eq $outcome) { $failure } else { $outcome }))
        Start-Sleep -Seconds 30
    }
    Write-Pair 'Time taken' ('{0} s' -f [math]::Round($clock.Elapsed.TotalSeconds))
    if ($null -eq $outcome) {
        Write-Pair 'Outcome' ('the scan could not run: {0}' -f $failure)
        $problems.Add('the scan could not run')
    } else {
        $scanned = $true
        $code = [int]$outcome
        if ($code -in $clean) {
            Write-Pair 'Outcome' ('no errors found ({0})' -f $outcome)
        } elseif ($code -in $repairedOnline) {
            Write-Pair 'Outcome' ('errors were found, and Windows repaired them online ({0})' -f $outcome)
            $advice.Add('Nothing more is needed now. Errors that come back point to the disk: look at its health.')
        } elseif ($code -in 6, 7) {
            Write-Pair 'Outcome' ('errors were found that need a short repair with the volume offline ({0})' -f $outcome)
            $problems.Add('the scan found errors that need a repair')
            $advice.Add(('Repair them with: chkdsk {0} /spotfix. It takes seconds; for the Windows drive it is done at the next restart.' -f $drive))
        } elseif ($code -eq 13) {
            Write-Pair 'Outcome' ('errors were found that need a full repair with the volume offline ({0})' -f $outcome)
            $problems.Add('the scan found errors that need a full repair')
            $advice.Add(('Repair them with: chkdsk {0} /f. It can take long; for the Windows drive it is done at the next restart.' -f $drive))
        } elseif ($code -eq 15) {
            Write-Pair 'Outcome' ('space is marked as used that no file uses ({0})' -f $outcome)
            $problems.Add('the scan found lost space')
            $advice.Add(('No data is at risk. The space is given back by: chkdsk {0} /f.' -f $drive))
        } elseif ($code -eq 9) {
            Write-Pair 'Outcome' ('another scan of this volume is running ({0})' -f $outcome)
            $problems.Add('another scan is running, so this one did not run')
            $advice.Add('Run the check again later.')
        } else {
            Write-Pair 'Outcome' ('the scan did not finish ({0})' -f $outcome)
            $problems.Add(('the scan did not finish ({0})' -f $outcome))
            $advice.Add('Run the check again; if it keeps failing, look at the System event log (source Chkdsk, Ntfs).')
        }
    }
    # What Windows now says of the volume: the scan's findings show here too.
    $asked = Invoke-StorageQuery 'Get-Volume' @{ DriveLetter = $letter }
    if ($asked.Silent) {
        Write-Output ''
        Write-Output $noAnswer
        exit 1
    }
    $after = $asked.Items | Select-Object -First 1
    if ($after) {
        Write-Pair 'Health now' $after.HealthStatus
        Write-Pair 'Status now' (@($after.OperationalStatus) -join ', ')
        $volume = $after
    }
}
Write-Output ''

if ([string]$volume.HealthStatus -ne 'Healthy' -and $problems.Count -eq 0) {
    $problems.Add(('Windows reports it as {0} ({1})' -f $volume.HealthStatus, (@($volume.OperationalStatus) -join ', ')))
    $advice.Add(('Look at the disk under it, and repair the file system with: chkdsk {0} /f.' -f $drive))
}

foreach ($line in $advice) { Write-Output $line }
if ($advice.Count -gt 0) { Write-Output '' }

if ($problems.Count -gt 0) {
    Write-Output ('Result: volume {0} needs attention: {1}.' -f $drive, ($problems -join '; '))
    exit 1
}
if ($scanned) {
    Write-Output ('Result: volume {0} has no file system errors that need a repair.' -f $drive)
} else {
    Write-Output ('Result: volume {0} reports healthy and is not marked dirty; it was not scanned.' -f $drive)
}
exit 0
