# Stand-ins of WP-I (images): a model of BITS, so the steps of iso_fetch run without a network. Dot-sourced inside the stand-in module (see standins.ps1).
#
# A job has the properties the steps read: JobId (a GUID), JobState (a name of BitsJobState), BytesTotal, BytesTransferred, Source and Destination. A job
# is made Transferring and stays so until a case says otherwise (Set-StandInBitsJob); Complete-BitsTransfer writes the job's payload to its destination, as
# BITS writes the finished file, and removes the job; a job that is not there is an error that -ErrorAction SilentlyContinue silences, as the real cmdlet's.
$script:BitsJobs = @{}

function Start-BitsTransfer {
    [CmdletBinding()]
    param([string]$Source, [string]$Destination, [switch]$Asynchronous, [string]$TransferType, [string]$Priority, [uint32]$RetryInterval, [uint32]$RetryTimeout, [string]$ProxyUsage, [string]$DisplayName)
    # A fault of a case (Set-StandInFault 'Start-BitsTransfer'): the real cmdlet's text names the source, which is what the steps must never copy.
    if ($script:IsoFaults -contains 'Start-BitsTransfer') { throw ('The source ' + $Source + ' could not be reached.') }
    $id = [guid]::NewGuid()
    $job = [pscustomobject]@{ JobId = $id; JobState = 'Transferring'; BytesTotal = [long]0; BytesTransferred = [long]0; DisplayName = $DisplayName; Source = $Source; Destination = $Destination; Payload = [byte[]]@() }
    $script:BitsJobs[$id.ToString()] = $job
    return $job
}

function Get-BitsTransfer {
    [CmdletBinding()]
    param([string]$JobId, [switch]$AllUsers)
    if ($PSBoundParameters.ContainsKey('JobId')) {
        $key = ([guid]$JobId).ToString()
        if ($script:BitsJobs.ContainsKey($key)) { return $script:BitsJobs[$key] }
        Write-Error -Message "The BITS job $JobId was not found." -Category ObjectNotFound
        return
    }
    return @($script:BitsJobs.Values)
}

# A job is held and let go as the real cmdlets do: the download step holds the job while it is told to refuse redirects.
function Suspend-BitsTransfer {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$BitsJob)
    process { $script:BitsJobs[([guid]$BitsJob.JobId).ToString()].JobState = 'Suspended' }
}
function Resume-BitsTransfer {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$BitsJob, [switch]$Asynchronous)
    process { $script:BitsJobs[([guid]$BitsJob.JobId).ToString()].JobState = 'Transferring' }
}

function Complete-BitsTransfer {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$BitsJob)
    process {
        $key = ([guid]$BitsJob.JobId).ToString()
        if (-not $script:BitsJobs.ContainsKey($key)) { Write-Error -Message 'The BITS job is not there.' -Category ObjectNotFound; return }
        $j = $script:BitsJobs[$key]
        [System.IO.File]::WriteAllBytes([string]$j.Destination, [byte[]]$j.Payload)
        $script:BitsJobs.Remove($key)
    }
}

function Remove-BitsTransfer {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$BitsJob)
    process {
        $key = ([guid]$BitsJob.JobId).ToString()
        $script:BitsJobs.Remove($key)
    }
}

# A case's hand on a job: its state (Transferring, Transferred, Error, Cancelled), or Gone to take it away, and the bytes Complete-BitsTransfer writes.
function Set-StandInBitsJob {
    param([string]$Id, [string]$State, [byte[]]$Payload = @(), $BytesTotal = $null, $BytesTransferred = $null)
    $key = ([guid]$Id).ToString()
    if ($State -eq 'Gone') { $script:BitsJobs.Remove($key); return }
    if (-not $script:BitsJobs.ContainsKey($key)) { throw "no stand-in BITS job $Id" }
    $j = $script:BitsJobs[$key]
    $j.JobState = $State
    # The counts as BITS gives them: a UInt64, and UInt64.MaxValue when the size is not known.
    if ($null -ne $BytesTotal) { $j.BytesTotal = $BytesTotal }
    if ($null -ne $BytesTransferred) { $j.BytesTransferred = $BytesTransferred }
    if ($Payload.Count -gt 0) { $j.Payload = $Payload; $j.BytesTotal = [long]$Payload.Count; $j.BytesTransferred = [long]$Payload.Count }
}

# Set-VMDvdDrive: the media of a drive changes in place. A null or empty path takes the image out; the drive itself, its place on the controller and its order stay.
function Set-VMDvdDrive {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$VMDvdDrive, [string]$Path)
    process {
        if ($Path -and -not (Test-Path -LiteralPath $Path)) { Write-Error -Message "The file $Path was not found." -Category ObjectNotFound; return }
        $VMDvdDrive.Path = $Path
    }
}

# A read of Hyper-V that fails, for a case: Set-StandInFault 'Get-VMSnapshot' makes that cmdlet throw; Set-StandInFault with no name clears it. The wrapper keeps the
# model's own Get-VMSnapshot and calls it when no fault is set.
$script:IsoFaults = @()
$script:IsoOriginalGetVMSnapshot = (Get-Item -LiteralPath 'function:Get-VMSnapshot').ScriptBlock
function Set-StandInFault {
    param([string[]]$Name = @())
    $script:IsoFaults = @($Name)
}
function Get-VMSnapshot {
    [CmdletBinding()]
    param([guid]$Id, [Parameter(ValueFromPipeline)]$VM, [string]$VMName, [string]$Name)
    process {
        if ($script:IsoFaults -contains 'Get-VMSnapshot') { throw 'Hyper-V could not read the checkpoints.' }
        & $script:IsoOriginalGetVMSnapshot @PSBoundParameters
    }
}
