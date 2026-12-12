# The steps of the "create" operation (contract section 6.6), run by the Hyper-V runner as SYSTEM: disk, promote, vm, clear_marker, start.
# The runner has hvlib's functions and this file; nothing else of the package. The plan the body made is in $E.params.
#
#   disk          W  a fixed or copied disk is written to <folder>\.easyrmm-partial-<opId8>\ by a VMMS job (onFail end)
#   promote       A  the staged disk is moved to its final name
#   vm            A  the machine: marked in its notes first, then configured; "...:ready" in the notes says it is whole
#   clear_marker  A  the marker goes
#   start         A  only when asked
#
# Safe states: after disk, a staged file only; after promote, the disk at its final name and no machine; after vm, a machine marked Incomplete.
# Nothing here deletes anything but through Remove-FileSafely and Remove-FolderIfEmpty, and only what this operation made (its journaled
# outputs): never an existing disk, a copy's source or an ISO.

function Get-CreateMarkerText($E) { return ('EasyRMM:creating:' + [string]$E.opId) }
function Get-CreateStageFolder($E) {
    return (Join-Path (Split-Path -Parent ([string]$E.params.diskFile)) ('.easyrmm-partial-' + ([string]$E.opId).Substring(0, 8)))
}
function Get-CreateStagedFile($E) { return (Join-Path (Get-CreateStageFolder $E) (Split-Path -Leaf ([string]$E.params.diskFile))) }
function Test-CreateWritesDisk($Q) {
    return ([string]$Q.diskMode -eq 'copy' -or ([string]$Q.diskMode -eq 'new' -and [string]$Q.diskType -eq 'fixed'))
}
function Get-CreateOutput($E, [string]$Kind) {
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq $Kind) { return $o } }
    return $null
}
# An output is journaled once: the same kind and value again (a step that runs a second time) adds nothing.
function Add-CreateOutput($E, [string]$Kind, [string]$Value, [int]$Step, [bool]$Candidate, $Size) {
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq $Kind -and [string]$o.value -eq $Value) { return } }
    $null = Add-OpOutput $E $Kind $Value $Step $Candidate $Size
}
# The machine this operation made, found by the marker in its notes.
function Find-CreateVm($E) {
    $marker = Get-CreateMarkerText $E
    foreach ($v in @(Hyper-V\Get-VM)) {
        if (([string]$v.Notes).StartsWith($marker, [StringComparison]::Ordinal)) { return $v }
    }
    return $null
}
# The same machine by the ID the journal kept, else by the marker.
function Get-CreatedVm($E) {
    $o = Get-CreateOutput $E 'vm'
    if ($null -ne $o) {
        $g = [guid]::Empty
        if ([guid]::TryParse([string]$o.value, [ref]$g)) {
            $found = @(Hyper-V\Get-VM -Id $g -ErrorAction SilentlyContinue)
            if ($found.Count -eq 1) { return $found[0] }
        }
    }
    return (Find-CreateVm $E)
}
function ConvertTo-CimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
function Get-CreateDiskFormat([string]$Path) {
    if ([System.IO.Path]::GetExtension($Path).ToLowerInvariant() -eq '.vhd') { return 2 }
    return 3
}
# A folder this operation made is journaled before it is made, so a rollback removes it when it is empty and never one that was there.
function New-CreateFolder($E, [string]$Folder, [int]$Step) {
    if (Test-Path -LiteralPath $Folder -PathType Container) { return }
    Add-CreateOutput $E 'folder' $Folder $Step $false $null
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($Folder)
}
# Newest first, so a folder goes before the one it is in; only an empty one goes.
function Remove-CreateFolders($E, [int]$Step) {
    $all = @($E.outputs)
    for ($i = $all.Count - 1; $i -ge 0; $i--) {
        if ([string]$all[$i].kind -eq 'folder' -and [int]$all[$i].step -eq $Step) { $null = Remove-FolderIfEmpty ([string]$all[$i].value) }
    }
}
# A refusal raised by Stop-With inside a try keeps its own code; anything else is mapped as Hyper-V's error.
function Stop-CreateFailure($Err) {
    $text = [string]$Err.Exception.Message
    if ($text.StartsWith('EASYRMM-STOP:', [StringComparison]::Ordinal)) { throw $Err }
    Stop-ForHyperVError $Err
}
function Remove-CreateFiles($E, [int]$Step, [string]$Kind, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne $Kind -or [int]$o.step -ne $Step -or [string]$o.state -eq 'promoted' -or [string]$o.state -eq 'gone') { continue }
        if (-not (Test-Path -LiteralPath ([string]$o.value) -PathType Leaf)) { continue }
        $r = Remove-FileSafely ([string]$o.value) $Ids
        if (-not $r.ok -and [string]$r.reason -ne 'missing') { Stop-With 'command_failed' 'A file this operation made could not be deleted. It is listed in Leftovers.' }
        Set-Prop $o 'state' 'gone'
    }
}

# ---- disk ----
function Test-Step-create-disk($E, $Step, $X) {
    $q = $E.params
    if ((Test-CreateWritesDisk $q) -and (Test-Path -LiteralPath ([string]$q.diskFile) -PathType Leaf) -and -not (Test-Path -LiteralPath (Get-CreateStagedFile $E) -PathType Leaf)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-create-disk($E, $Step, $X) {
    $q = $E.params
    if (-not (Test-CreateWritesDisk $q)) { return @{ skip = $true } }
    Import-HyperV
    $stage = Get-CreateStageFolder $E
    $staged = Get-CreateStagedFile $E
    $mode = [string]$q.diskMode
    # A file an earlier try left is this operation's own: it goes before the step starts again.
    if (Test-Path -LiteralPath $staged -PathType Leaf) {
        $r = Remove-FileSafely $staged $null
        if (-not $r.ok -and [string]$r.reason -ne 'missing') { Stop-With 'command_failed' 'A file an earlier try left in the staging folder could not be removed, so the disk was not written again.' }
    }
    # Everything the step will write is journaled before it is written (contract 1.4).
    $size = $null
    if ($mode -eq 'new') { $size = [long]$q.diskSizeBytes }
    Add-CreateOutput $E 'stagingFolder' $stage 0 $true $null
    Add-CreateOutput $E 'stagedFile' $staged 0 $true $size
    $null = Save-OpEntry $E $false
    New-CreateFolder $E ([string]$q.parent) 0
    New-CreateFolder $E ([string]$q.folder) 0
    New-CreateFolder $E (Split-Path -Parent ([string]$q.diskFile)) 0
    $null = [System.IO.Directory]::CreateDirectory($stage)
    $ims = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]
    $format = Get-CreateDiskFormat ([string]$q.diskFile)
    if ($mode -eq 'new') {
        $sector = 4096
        if ($format -eq 2) { $sector = 512 }
        $sd = New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property @{ Type = [uint16]2; Format = [uint16]$format; Path = $staged; MaxInternalSize = [uint64]$q.diskSizeBytes; BlockSize = [uint32]0; LogicalSectorSize = [uint32]512; PhysicalSectorSize = [uint32]$sector }
        $r = Invoke-CimMethod -InputObject $ims -MethodName CreateVirtualHardDisk -Arguments @{ VirtualDiskSettingData = (ConvertTo-CimText $sd) } -ErrorAction Stop
    } else {
        # A copy is made by the storage service, as a job Hyper-V owns: the disk's type is kept (a differencing disk becomes a dynamic one).
        $info = Hyper-V\Get-VHD -Path ([string]$q.sourcePath) -ErrorAction Stop
        $type = 3
        if ($info.VhdType.ToString() -eq 'Fixed') { $type = 2 }
        $sd = New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property @{ Type = [uint16]$type; Format = [uint16]$format; Path = $staged }
        $r = Invoke-CimMethod -InputObject $ims -MethodName ConvertVirtualHardDisk -Arguments @{ SourcePath = [string]$q.sourcePath; VirtualDiskSettingData = (ConvertTo-CimText $sd) } -ErrorAction Stop
    }
    $rv = [int]$r.ReturnValue
    if ($rv -eq 0) { return @{ done = $true } }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    return @{ jobId = [string]$r.Job.InstanceID; jobKind = 'vmms' }
}
function Undo-delete_staged_disk($E, $Step, $Ids) {
    Remove-CreateFiles $E 0 'stagedFile' $Ids
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq 'stagingFolder') { $null = Remove-FolderIfEmpty ([string]$o.value) }
    }
    Remove-CreateFolders $E 0
}

# ---- promote ----
function Test-Step-create-promote($E, $Step, $X) {
    $q = $E.params
    if (-not (Test-CreateWritesDisk $q)) { return 'done' }
    if ((Test-Path -LiteralPath ([string]$q.diskFile) -PathType Leaf) -and -not (Test-Path -LiteralPath (Get-CreateStagedFile $E) -PathType Leaf)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-create-promote($E, $Step, $X) {
    $q = $E.params
    if (-not (Test-CreateWritesDisk $q)) { return @{ skip = $true } }
    $final = [string]$q.diskFile
    $staged = Get-CreateStagedFile $E
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A file with the name of the disk is there already, so the disk was not moved.' }
    if (-not (Test-Path -LiteralPath $staged -PathType Leaf)) { Stop-With 'not_found' 'The disk that was written is not in the staging folder.' }
    Add-CreateOutput $E 'file' $final 1 $false $null
    $null = Save-OpEntry $E $false
    [System.IO.File]::Move($staged, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagedFile') { Set-Prop $o 'state' 'promoted' } }
    $null = Remove-FolderIfEmpty (Get-CreateStageFolder $E)
    return @{ done = $true }
}
function Undo-delete_final_disk($E, $Step, $Ids) {
    Remove-CreateFiles $E 1 'file' $Ids
}

# ---- vm ----
function Test-Step-create-vm($E, $Step, $X) {
    $vm = Find-CreateVm $E
    if ($null -eq $vm) { $vm = Get-CreatedVm $E }
    if ($null -ne $vm -and ([string]$vm.Notes).EndsWith(':ready', [StringComparison]::Ordinal)) { return 'done' }
    if ($null -ne $vm -and -not ([string]$vm.Notes).StartsWith('EasyRMM:creating:', [StringComparison]::Ordinal)) { return 'done' }
    return 'notdone'
}
function Set-CreateConfiguration($E, $Vm) {
    $q = $E.params
    Hyper-V\Set-VMProcessor -VM $Vm -Count ([int]$q.cpuCount) -ErrorAction Stop
    if ($q.memoryDynamic -eq $true) {
        Hyper-V\Set-VMMemory -VM $Vm -DynamicMemoryEnabled $true -StartupBytes ([long]$q.memoryStartupBytes) -MinimumBytes ([long]$q.memoryMinBytes) -MaximumBytes ([long]$q.memoryMaxBytes) -ErrorAction Stop
    } else {
        Hyper-V\Set-VMMemory -VM $Vm -DynamicMemoryEnabled $false -StartupBytes ([long]$q.memoryStartupBytes) -ErrorAction Stop
    }
    # The adapter: the one New-VM made, or one added. It is connected to the switch by the switch object, found by its ID.
    $nics = @(Hyper-V\Get-VMNetworkAdapter -VM $Vm)
    if ($nics.Count -eq 0) { Hyper-V\Add-VMNetworkAdapter -VM $Vm -ErrorAction Stop }
    if ([string]$q.switchId -ne '') {
        $g = [guid]::Empty
        $sw = @()
        if ([guid]::TryParse([string]$q.switchId, [ref]$g)) { $sw = @(Hyper-V\Get-VMSwitch -Id $g -ErrorAction SilentlyContinue) }
        if ($sw.Count -ne 1) { Stop-With 'switch_missing' 'The virtual switch is not there any more.' }
        $nic = @(Hyper-V\Get-VMNetworkAdapter -VM $Vm)[0]
        Hyper-V\Connect-VMNetworkAdapter -VMNetworkAdapter $nic -VMSwitch $sw[0] -ErrorAction Stop
    }
    if ([int]$q.vlanId -gt 0) {
        $nic = @(Hyper-V\Get-VMNetworkAdapter -VM $Vm)[0]
        Hyper-V\Set-VMNetworkAdapterVlan -VMNetworkAdapter $nic -Access -VlanId ([int]$q.vlanId) -ErrorAction Stop
    }
    if ([string]$q.diskFile -ne '' -and [string]$q.diskMode -ne 'none') {
        $have = @(Hyper-V\Get-VMHardDiskDrive -VM $Vm | Where-Object { ([string]$_.Path).Equals([string]$q.diskFile, [StringComparison]::OrdinalIgnoreCase) })
        if ($have.Count -eq 0) { Hyper-V\Add-VMHardDiskDrive -VM $Vm -Path ([string]$q.diskFile) -ErrorAction Stop }
    }
    if ([string]$q.isoPath -ne '') {
        $have = @(Hyper-V\Get-VMDvdDrive -VM $Vm | Where-Object { ([string]$_.Path).Equals([string]$q.isoPath, [StringComparison]::OrdinalIgnoreCase) })
        if ($have.Count -eq 0) { Hyper-V\Add-VMDvdDrive -VM $Vm -Path ([string]$q.isoPath) -ErrorAction Stop }
    }
    if ([int]$q.generation -eq 2) {
        if ($q.secureBoot -eq $true) {
            Hyper-V\Set-VMFirmware -VM $Vm -EnableSecureBoot On -SecureBootTemplate ([string]$q.secureBootTemplate) -ErrorAction Stop
        } else {
            Hyper-V\Set-VMFirmware -VM $Vm -EnableSecureBoot Off -ErrorAction Stop
        }
        # The first thing to start is the installation disc when there is one, else the disk.
        $first = $null
        if ([string]$q.isoPath -ne '') { $first = @(Hyper-V\Get-VMDvdDrive -VM $Vm)[0] } elseif ([string]$q.diskFile -ne '' -and [string]$q.diskMode -ne 'none') { $first = @(Hyper-V\Get-VMHardDiskDrive -VM $Vm)[0] }
        if ($null -ne $first) { Hyper-V\Set-VMFirmware -VM $Vm -FirstBootDevice $first -ErrorAction Stop }
        if ($q.tpm -eq $true) {
            $kp = Hyper-V\Get-VMKeyProtector -VM $Vm
            if (@($kp).Count -le 4) { Hyper-V\Set-VMKeyProtector -VM $Vm -NewLocalKeyProtector -ErrorAction Stop }
            Hyper-V\Enable-VMTPM -VM $Vm -ErrorAction Stop
        }
    }
    $opt = @{}
    switch ([string]$q.autoStartAction) { 'nothing' { $opt['AutomaticStartAction'] = 'Nothing' } 'start_if_running' { $opt['AutomaticStartAction'] = 'StartIfRunning' } 'start' { $opt['AutomaticStartAction'] = 'Start' } }
    switch ([string]$q.autoStopAction) { 'save' { $opt['AutomaticStopAction'] = 'Save' } 'turn_off' { $opt['AutomaticStopAction'] = 'TurnOff' } 'shut_down' { $opt['AutomaticStopAction'] = 'ShutDown' } }
    switch ([string]$q.checkpointType) { 'disabled' { $opt['CheckpointType'] = 'Disabled' } 'production' { $opt['CheckpointType'] = 'Production' } 'production_only' { $opt['CheckpointType'] = 'ProductionOnly' } 'standard' { $opt['CheckpointType'] = 'Standard' } }
    if ([string]$q.autoStartAction -ne '') { $opt['AutomaticStartDelay'] = [int]$q.autoStartDelay }
    if ($opt.Count -gt 0) { Hyper-V\Set-VM -VM $Vm @opt -ErrorAction Stop }
}
function Invoke-Step-create-vm($E, $Step, $X) {
    Import-HyperV
    $q = $E.params
    $marker = Get-CreateMarkerText $E
    $idx = [int]$Step.index
    $vm = Find-CreateVm $E
    try {
        if ($null -eq $vm) {
            # The disk a dynamic or differencing machine starts with is made here, in one quick call; it is journaled first.
            $mode = [string]$q.diskMode
            $makesDisk = (($mode -eq 'new' -and [string]$q.diskType -ne 'fixed') -or $mode -eq 'differencing')
            New-CreateFolder $E ([string]$q.parent) $idx
            New-CreateFolder $E ([string]$q.folder) $idx
            if ($makesDisk -and -not (Test-Path -LiteralPath ([string]$q.diskFile))) {
                Add-CreateOutput $E 'file' ([string]$q.diskFile) $idx $false $null
                $null = Save-OpEntry $E $false
                New-CreateFolder $E (Split-Path -Parent ([string]$q.diskFile)) $idx
                if ($mode -eq 'new') { $null = Hyper-V\New-VHD -Path ([string]$q.diskFile) -SizeBytes ([uint64]$q.diskSizeBytes) -Dynamic -ErrorAction Stop }
                else { $null = Hyper-V\New-VHD -Path ([string]$q.diskFile) -ParentPath ([string]$q.parentPath) -Differencing -ErrorAction Stop }
            }
            Add-CreateOutput $E 'vmMarker' $marker $idx $false $null
            $null = Save-OpEntry $E $false
            $vm = Hyper-V\New-VM -Name ([string]$q.name) -Generation ([int]$q.generation) -MemoryStartupBytes ([long]$q.memoryStartupBytes) -NoVHD -Path ([string]$q.parent) -ErrorAction Stop
            Hyper-V\Set-VM -VM $vm -Notes $marker -ErrorAction Stop
            Add-CreateOutput $E 'vm' (ConvertTo-GuidText $vm.Id) $idx $false $null
            $null = Save-OpEntry $E $false
        }
        $vm = Hyper-V\Get-VM -Id $vm.Id -ErrorAction Stop
        Set-CreateConfiguration $E $vm
        Hyper-V\Set-VM -VM $vm -Notes ($marker + ':ready') -ErrorAction Stop
    } catch {
        Stop-CreateFailure $_
    }
    return @{ done = $true }
}
function Undo-remove_vm($E, $Step, $Ids) {
    Import-HyperV
    $vm = Get-CreatedVm $E
    if ($null -ne $vm) {
        if ((ConvertTo-EnumText $vm.State) -ne 'off') { Stop-With 'vm_running' 'The virtual machine was started. Turn it off first, then roll back again.' }
        $root = [string]$vm.Path
        try { Hyper-V\Remove-VM -VM $vm -Force -ErrorAction Stop } catch { Stop-ForHyperVError $_ }
        if ($root -ne '') {
            foreach ($sub in @('Virtual Machines', 'Snapshots', 'Virtual Hard Disks')) { $null = Remove-FolderIfEmpty (Join-Path $root $sub) }
        }
    }
    Remove-CreateFiles $E ([int]$Step.index) 'file' $Ids
    Remove-CreateFolders $E ([int]$Step.index)
}

# ---- clear_marker ----
function Test-Step-create-clear_marker($E, $Step, $X) {
    $vm = Get-CreatedVm $E
    if ($null -ne $vm -and -not ([string]$vm.Notes).StartsWith('EasyRMM:creating:', [StringComparison]::Ordinal)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-create-clear_marker($E, $Step, $X) {
    Import-HyperV
    $vm = Get-CreatedVm $E
    if ($null -eq $vm) { Stop-With 'not_found' 'The virtual machine this operation made is not there.' }
    try { Hyper-V\Set-VM -VM $vm -Notes '' -ErrorAction Stop } catch { Stop-ForHyperVError $_ }
    return @{ done = $true }
}

# ---- start ----
function Test-Step-create-start($E, $Step, $X) {
    $vm = Get-CreatedVm $E
    if ($null -eq $vm) { return 'notdone' }
    $state = ConvertTo-EnumText $vm.State
    if ($state -eq 'running' -or $state -eq 'starting') { return 'done' }
    return 'notdone'
}
function Invoke-Step-create-start($E, $Step, $X) {
    if ($E.params.start -ne $true) { return @{ skip = $true } }
    Import-HyperV
    $vm = Get-CreatedVm $E
    if ($null -eq $vm) { Stop-With 'not_found' 'The virtual machine this operation made is not there.' }
    try { Hyper-V\Start-VM -VM $vm -ErrorAction Stop } catch { Stop-ForHyperVError $_ }
    return @{ done = $true }
}

# ---- where the operation is safely paused, from the first step that is not done ----
function Get-Safe-create($E) {
    $next = ''
    foreach ($s in @($E.steps)) {
        if ([string]$s.state -ne 'done' -and [string]$s.state -ne 'skipped') { $next = [string]$s.name; break }
    }
    switch ($next) {
        'disk' { return [pscustomobject]@{ code = 'create.staged'; text = 'Nothing is made yet. A disk may be partly written in a staging folder. Resume writes it again; Roll back deletes it.' } }
        'promote' { return [pscustomobject]@{ code = 'create.disk_staged'; text = 'The disk is written, in a staging folder, and no virtual machine exists yet. Resume moves it into place; Roll back deletes it.' } }
        'vm' { return [pscustomobject]@{ code = 'create.disk_ready'; text = 'The disk is at its final name and no virtual machine exists yet. Resume makes the machine; Roll back deletes the disk.' } }
        'clear_marker' { return [pscustomobject]@{ code = 'create.vm_incomplete'; text = 'The virtual machine is made and marked Incomplete. Resume finishes it; Roll back removes it and the disk this operation made.' } }
        'start' { return [pscustomobject]@{ code = 'create.not_started'; text = 'The virtual machine is made and complete but not started. Resume starts it; Roll back removes it and the disk this operation made.' } }
    }
    return [pscustomobject]@{ code = 'create.done'; text = 'The virtual machine is made.' }
}
