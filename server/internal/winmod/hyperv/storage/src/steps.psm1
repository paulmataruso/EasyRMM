# The steps of the virtual disk package (ADR-0099 section 1b.5, contract section 6.6). The runner loads this file for an operation whose entry
# names its SHA-256, and calls these functions with the entry ($E), the step ($Step) and an extra value ($X).
#
#   kind write  (vhd_create, vhd_copy, vhd_convert)  job (W, end): a VMMS storage job writes the disk into <folder>\.easyrmm-partial-<opId8>\
#                                                    promote (A): the finished disk is moved to its name
#   kind job    (vhd_compact, vhd_expand, vhd_shrink, vhd_merge)  job (A, end): one VMMS storage job on the disk in place
#
# The journal's params: path is the file the operation makes or changes (for write, the final name), source is the disk a copy or a convert reads,
# type, format ('vhd' or 'vhdx'), sizeBytes, parentPath, mode. Nothing here cancels a job or deletes a file except through Remove-FileSafely.

function Get-StImageService {
    return @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]
}
function ConvertTo-StCimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
# Msvm_VirtualHardDiskSettingData: Type 2 fixed, 3 dynamic, 4 differencing; Format 2 VHD, 3 VHDX.
function New-StDiskSetting([string]$Type, [string]$Format, [string]$Path, [string]$Parent, [uint64]$Size) {
    $t = 3
    if ($Type -eq 'fixed') { $t = 2 } elseif ($Type -eq 'differencing') { $t = 4 }
    $f = 3
    $physical = 4096
    if ($Format -eq 'vhd') { $f = 2; $physical = 512 }
    $prop = @{ Type = [uint16]$t; Format = [uint16]$f; Path = $Path; LogicalSectorSize = [uint32]512; PhysicalSectorSize = [uint32]$physical; BlockSize = [uint32]0 }
    if ($t -eq 4) { $prop['ParentPath'] = $Parent } else { $prop['MaxInternalSize'] = $Size }
    return (New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property $prop)
}
# Starts one storage job and returns what the runner writes down: the job's ID, or done when Hyper-V finished at once.
function Start-StImageJob([string]$Method, $Arguments) {
    $r = Invoke-CimMethod -InputObject (Get-StImageService) -MethodName $Method -Arguments $Arguments -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -eq 0) { return @{ done = $true } }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    return @{ jobId = [string]$r.Job.InstanceID; jobKind = 'vmms' }
}
# An output is written once, however many times a step is started.
function Add-StOutput($E, [string]$Kind, [string]$Value, [int]$Step, [bool]$Candidate, $Size) {
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq $Kind -and [string]$o.value -eq $Value) { return } }
    $null = Add-OpOutput $E $Kind $Value $Step $Candidate $Size
}
function Get-StStage($E) {
    $final = [string]$E.params.path
    return (Join-Path (Split-Path -Parent $final) ('.easyrmm-partial-' + ([string]$E.opId).Substring(0, 8)))
}

# ---- kind write ----
function Invoke-Step-write-job($E, $Step, $X) {
    $q = $E.params
    $final = [string]$q.path
    $stage = Get-StStage $E
    $staged = Join-Path $stage (Split-Path -Leaf $final)
    # Everything the step will write is journaled, and flushed, before it is written (contract 1.4).
    Add-StOutput $E 'stagingFolder' $stage 0 $true $null
    Add-StOutput $E 'stagedFile' $staged 0 $true ([long]$q.sizeBytes)
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($stage)
    # A step that is started again (after a Resume) writes again: what an earlier try left in the staging folder goes first.
    if (Test-Path -LiteralPath $staged) {
        $gone = Remove-FileSafely $staged $null
        if (-not $gone.ok) { Stop-With 'command_failed' 'A partly written file of an earlier try is still in the staging folder, and could not be removed.' }
    }
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file with that name already exists.' }
    $type = [string]$q.type
    $format = [string]$q.format
    switch ([string]$E.action) {
        'vhd_create' {
            $sd = New-StDiskSetting $type $format $staged ([string]$q.parentPath) ([uint64]$q.sizeBytes)
            return (Start-StImageJob 'CreateVirtualHardDisk' @{ VirtualDiskSettingData = (ConvertTo-StCimText $sd) })
        }
        'vhd_copy' {
            $sd = New-StDiskSetting $type $format $staged '' ([uint64]$q.sizeBytes)
            return (Start-StImageJob 'ConvertVirtualHardDisk' @{ SourcePath = [string]$q.source; VirtualDiskSettingData = (ConvertTo-StCimText $sd) })
        }
        'vhd_convert' {
            $sd = New-StDiskSetting $type $format $staged '' ([uint64]$q.sizeBytes)
            return (Start-StImageJob 'ConvertVirtualHardDisk' @{ SourcePath = [string]$q.source; VirtualDiskSettingData = (ConvertTo-StCimText $sd) })
        }
    }
    Stop-With 'not_supported' 'This version of the runner has no such step.'
}
function Test-Step-write-promote($E, $Step, $X) {
    $final = [string]$E.params.path
    $staged = Join-Path (Get-StStage $E) (Split-Path -Leaf $final)
    if ((Test-Path -LiteralPath $final -PathType Leaf) -and -not (Test-Path -LiteralPath $staged)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-write-promote($E, $Step, $X) {
    $final = [string]$E.params.path
    $stage = Get-StStage $E
    $staged = Join-Path $stage (Split-Path -Leaf $final)
    if (-not (Test-Path -LiteralPath $staged -PathType Leaf)) { Stop-With 'not_found' 'The finished disk is not in the staging folder.' }
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file with that name already exists.' }
    Add-StOutput $E 'file' $final 1 $false $null
    $null = Save-OpEntry $E $false
    [System.IO.File]::Move($staged, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagedFile' -and [string]$o.value -eq $staged) { Set-Prop $o 'state' 'promoted' } }
    $null = Remove-FolderIfEmpty $stage
    return @{ done = $true }
}
# Roll back of the job step: the partly or fully written staged file goes, and the staging folder when it is empty.
function Undo-delete_staged($E, $Step, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq 'stagedFile' -and [string]$o.state -ne 'promoted' -and [string]$o.state -ne 'gone' -and (Test-Path -LiteralPath ([string]$o.value))) {
            $r = Remove-FileSafely ([string]$o.value) $Ids
            if ($r.ok) { Set-Prop $o 'state' 'gone' }
        }
    }
    $null = Remove-FolderIfEmpty (Get-StStage $E)
}
# Roll back of the promote step: the disk this operation moved to its name goes, unless anything uses it by now.
function Undo-delete_promoted($E, $Step, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq 'file' -and [string]$o.state -ne 'gone' -and (Test-Path -LiteralPath ([string]$o.value))) {
            $r = Remove-FileSafely ([string]$o.value) $Ids
            if ($r.ok) { Set-Prop $o 'state' 'gone' } else { Stop-With 'vhd_in_use' 'The disk this operation made is in use now, so it was not deleted.' }
        }
    }
}
function Get-Safe-write($E) {
    return [pscustomobject]@{ code = 'write.staged'; text = 'A disk file may be partly written in the staging folder next to its final name. Resume writes it again; Roll back deletes it. No virtual machine uses it.' }
}

# ---- kind job ----
function Invoke-Step-job-job($E, $Step, $X) {
    $q = $E.params
    $path = [string]$q.path
    Add-StOutput $E 'file' $path 0 $false $null
    $null = Save-OpEntry $E $false
    switch ([string]$E.action) {
        'vhd_compact' {
            $mode = 3
            if ([string]$q.mode -eq 'prezeroed') { $mode = 4 }
            return (Start-StImageJob 'CompactVirtualHardDisk' @{ Path = $path; Mode = [uint16]$mode })
        }
        'vhd_expand' { return (Start-StImageJob 'ResizeVirtualHardDisk' @{ Path = $path; MaxInternalSize = [uint64]$q.sizeBytes }) }
        'vhd_shrink' { return (Start-StImageJob 'ResizeVirtualHardDisk' @{ Path = $path; MaxInternalSize = [uint64]$q.sizeBytes }) }
        'vhd_merge' { return (Start-StImageJob 'MergeVirtualHardDisk' @{ SourcePath = $path; DestinationPath = [string]$q.parentPath }) }
    }
    Stop-With 'not_supported' 'This version of the runner has no such step.'
}
# What a step that is started again asks first: is the effect there already (a resize that reached its size, a merge whose child is gone).
function Test-Step-job-job($E, $Step, $X) {
    $q = $E.params
    $path = [string]$q.path
    $a = [string]$E.action
    try {
        if ($a -eq 'vhd_merge') {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return 'done' }
            return 'notdone'
        }
        $v = Hyper-V\Get-VHD -Path $path -ErrorAction Stop
        if ($a -eq 'vhd_expand' -and [long]$v.Size -ge [long]$q.sizeBytes) { return 'done' }
        if ($a -eq 'vhd_shrink' -and [long]$v.Size -le [long]$q.sizeBytes) { return 'done' }
    } catch { return 'notdone' }
    return 'notdone'
}
function Get-Safe-job($E) {
    return [pscustomobject]@{ code = 'job.disk'; text = 'The disk is being changed in place by Hyper-V. Do not use it until the job ends. Resume asks Hyper-V again; there is nothing to roll back.' }
}
