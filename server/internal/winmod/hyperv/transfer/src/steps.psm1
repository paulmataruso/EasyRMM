# WP-T: the steps of the transfer package's operations (ADR-0099 section 1b.5; contract section 6.6). The runner imports this file by its SHA-256 and calls
# Invoke-Step-<kind>-<step>, Test-Step-..., Undo-<rollback> and Get-Safe-<kind>. It runs as SYSTEM in the runner, which has no $p: nothing here reads a parameter.

# ==== planned virtual machines (WP-T): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
function ConvertTo-TxCimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
function Get-TxService {
    return @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemManagementService)[0]
}
# The system of a class (Msvm_ComputerSystem, or Msvm_PlannedComputerSystem for a planned VM) whose name is this ID, or $null.
function Get-TxSystem([string]$Id, [string]$Class) {
    $want = $Id.ToLowerInvariant()
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName $Class)) {
        if (([string]$s.Name).ToLowerInvariant() -eq $want) { return $s }
    }
    return $null
}
function Get-TxJobId($Result) {
    $job = Get-Prop $Result 'Job'
    if ($null -eq $job) { return '' }
    return [string](Get-Prop $job 'InstanceID')
}
# The errors a failed or warned job lists (GetErrorEx): {code, message, source}. code is Hyper-V's own message number.
function Get-TxJobItems($Job) {
    $items = @()
    try {
        $e = Invoke-CimMethod -InputObject $Job -MethodName GetErrorEx -ErrorAction Stop
        foreach ($t in @($e.Errors)) {
            $x = [xml]([string]$t)
            $code = 0
            $msg = ''
            $src = ''
            foreach ($pr in @($x.INSTANCE.PROPERTY)) {
                $v = ''
                if ($null -ne $pr.PSObject.Properties['VALUE']) { $v = [string]$pr.VALUE }
                $n = [string]$pr.NAME
                if ($n -eq 'MessageID') { $m = 0; if ([int]::TryParse($v, [ref]$m)) { $code = $m } }
                elseif ($n -eq 'Message') { $msg = $v }
                elseif ($n -eq 'ErrorSource') { $src = $v }
            }
            $items += [pscustomobject][ordered]@{ code = $code; message = $msg; source = $src }
        }
    } catch { $null = $_ }
    return @($items)
}
# Waits at most $Seconds for a job that a CIM method started, read by its ID. It only watches: nothing here cancels a job.
# {done, state, errorCode, text, items}: done is false when the job is still going or can no longer be found.
function Wait-TxJob([string]$JobId, [int]$Seconds) {
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $j = Get-JobById $JobId
        if ($null -eq $j) { return [pscustomobject]@{ done = $false; state = 0; errorCode = 0; text = ''; items = @() } }
        $state = [int]$j.JobState
        if (-not (Test-JobActive $state)) {
            $items = @()
            if ($state -ne 7) { $items = @(Get-TxJobItems $j) }
            return [pscustomobject]@{ done = $true; state = $state; errorCode = [int]$j.ErrorCode; text = [string]$j.ErrorDescription; items = $items }
        }
        if ([datetime]::UtcNow -ge $until) { return [pscustomobject]@{ done = $false; state = $state; errorCode = 0; text = ''; items = @() } }
        Start-Sleep -Milliseconds 500
    }
}
# The answer of a CIM method that must finish within $Seconds: 0 or a job that ended well is $null; anything else is the wait's result.
function Complete-TxCall($Result, [int]$Seconds) {
    $rv = [int]$Result.ReturnValue
    if ($rv -eq 0) { return $null }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    $w = Wait-TxJob (Get-TxJobId $Result) $Seconds
    if ($w.done -and $w.state -eq 7) { return $null }
    return $w
}
function Get-TxSettings($Planned) {
    foreach ($s in @(Get-CimAssociatedInstance -InputObject $Planned -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)) { return $s }
    return $null
}
function Get-TxParts($Settings, [string]$Class) {
    return @(Get-CimAssociatedInstance -InputObject $Settings -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName $Class)
}
# Changes one resource setting of a planned VM (a disk's file, an adapter's switch) and waits for Hyper-V to finish.
function Set-TxResource($Instance) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-TxCimText $Instance) } -ErrorAction Stop
    $w = Complete-TxCall $r 60
    if ($null -ne $w) { Stop-With 'command_failed' 'Hyper-V could not change the planned virtual machine.' }
}
# Destroys a planned VM by its ID: only a Msvm_PlannedComputerSystem is ever looked at, never a registered VM. True when it is gone.
function Remove-TxPlanned([string]$Id) {
    $sys = Get-TxSystem $Id 'Msvm_PlannedComputerSystem'
    if ($null -eq $sys) { return $true }
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName DestroySystem -Arguments @{ AffectedSystem = $sys } -ErrorAction Stop
    $w = Complete-TxCall $r 60
    return ($null -eq $w)
}
function Test-TxInside([string]$Path, [string]$Root) {
    if ([string]::IsNullOrEmpty($Path) -or [string]::IsNullOrEmpty($Root)) { return $false }
    $full = ''
    $base = ''
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        $base = [System.IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    } catch { return $false }
    return $full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)
}
# What a planned VM attaches: {setting, kind, path}. kind is disk (a virtual hard disk), passthrough (a physical disk) or removable (a DVD or floppy image).
function Get-TxDisks($Settings) {
    $rows = @()
    foreach ($d in @(Get-TxParts $Settings 'Msvm_StorageAllocationSettingData')) {
        $sub = [string]$d.ResourceSubType
        $path = ''
        $hr = @($d.HostResource)
        if ($hr.Count -gt 0 -and $null -ne $hr[0]) { $path = [string]$hr[0] }
        $kind = 'removable'
        if ($sub.IndexOf('Virtual Hard Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $kind = 'disk' }
        elseif ($sub.IndexOf('Physical Disk', [StringComparison]::OrdinalIgnoreCase) -ge 0) { $kind = 'passthrough' }
        $rows += [pscustomobject]@{ setting = $d; kind = $kind; path = $path }
    }
    return @($rows)
}
# A disk file an export made: in the folder's "Virtual Hard Disks", or the one file of that name anywhere under the folder.
function Find-TxDiskFile([string]$Root, [string]$Name) {
    if ([string]::IsNullOrEmpty($Name)) { return '' }
    $direct = Join-Path (Join-Path $Root 'Virtual Hard Disks') $Name
    if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
    $found = @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name.Equals($Name, [StringComparison]::OrdinalIgnoreCase) })
    if ($found.Count -eq 1) { return [string]$found[0].FullName }
    return ''
}
# Another VM, checkpoint or disk chain that uses the file ('in_use'), not counting the planned VM itself; '' when none does.
function Get-TxOtherUse($Fu, [string]$Path, [string]$PlannedId) {
    $c = $Path.TrimEnd('\').ToLowerInvariant()
    foreach ($key in @($Fu.Roots.Keys)) {
        $r = $Fu.Roots[$key]
        if ([string]$r.kind -eq 'planned' -and [string]$r.owner -eq $PlannedId) { continue }
        if ($key -eq $c) { return 'in_use' }
    }
    if ($Fu.Disk.Files.ContainsKey($c)) { return 'in_use' }
    return ''
}
# Where each file the planned VM names really is. An export keeps the disks' old, absolute paths in its configuration, so a disk is
# taken from the import folder (the copy the export made), never from where the old VM kept it. Every disk must end up inside the
# folder, be a virtual hard disk file, pass the path rules and be no other VM's. A DVD or floppy image outside the folder is ejected.
# Returns rows {kind, name, path, state}; state is ok, repointed, ejected, missing, outside, in_use, not_a_disk or passthrough.
# $Apply writes the repoints and ejects (ModifyResourceSettings on the planned VM); nothing else changes.
function Resolve-TxDisks($Settings, [string]$Root, $Fu, [string]$PlannedId, [bool]$Apply) {
    $out = @()
    foreach ($d in @(Get-TxDisks $Settings)) {
        $name = ''
        if ($d.path -ne '') { $name = [System.IO.Path]::GetFileName($d.path) }
        $state = 'ok'
        $want = $d.path
        if ($d.kind -eq 'passthrough') {
            $state = 'passthrough'
        } elseif ($d.kind -eq 'removable') {
            if ($d.path -ne '' -and -not ((Test-TxInside $d.path $Root) -and (Test-Path -LiteralPath $d.path -PathType Leaf))) {
                $state = 'ejected'
                if ($Apply) { $d.setting.HostResource = @(); Set-TxResource $d.setting }
            }
        } else {
            $want = ''
            if ($d.path -ne '' -and (Test-TxInside $d.path $Root) -and (Test-Path -LiteralPath $d.path -PathType Leaf)) { $want = $d.path } else { $want = Find-TxDiskFile $Root $name }
            if ($want -eq '') {
                $state = 'outside'
                if ($d.path -ne '' -and (Test-TxInside $d.path $Root)) { $state = 'missing' }
            } elseif ([System.IO.Path]::GetExtension($want).ToLowerInvariant() -notmatch '^\.(vhd|vhdx|avhd|avhdx)$') {
                $state = 'not_a_disk'
            } elseif ((Get-PathReason $want) -ne '') {
                $state = 'outside'
            } elseif ((Get-TxOtherUse $Fu $want $PlannedId) -ne '') {
                $state = 'in_use'
            } elseif (-not $want.Equals($d.path, [StringComparison]::OrdinalIgnoreCase)) {
                $state = 'repointed'
                if ($Apply) { $d.setting.HostResource = @($want); Set-TxResource $d.setting }
            }
        }
        $out += [pscustomobject][ordered]@{ kind = $d.kind; name = $name; path = $want; state = $state }
    }
    return @($out)
}
# The adapters of a planned VM: {setting, name, switchId}; switchId is the GUID of the switch the adapter was connected to, or ''.
function Get-TxAdapters($Settings) {
    $rows = @()
    foreach ($n in @(Get-TxParts $Settings 'Msvm_EthernetPortAllocationSettingData')) {
        $hr = @($n.HostResource)
        $ref = ''
        if ($hr.Count -gt 0 -and $null -ne $hr[0]) { $ref = [string]$hr[0] }
        $sid = ''
        $m = [regex]::Match($ref, 'Name="([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})"')
        if ($m.Success) { $sid = $m.Groups[1].Value.ToLowerInvariant() }
        $rows += [pscustomobject]@{ setting = $n; name = [string]$n.ElementName; switchId = $sid }
    }
    return @($rows)
}
function Get-TxSwitchIds {
    $set = @{}
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualEthernetSwitch)) { $set[([string]$s.Name).ToLowerInvariant()] = $true }
    return $set
}
function Get-TxSwitchRef([string]$SwitchId) {
    return ('\\' + [Environment]::MachineName + '\root\virtualization\v2:Msvm_VirtualEthernetSwitch.CreationClassName="Msvm_VirtualEthernetSwitch",Name="' + $SwitchId.ToUpperInvariant() + '"')
}
# An adapter whose switch is not on this host is connected to $SwitchId, or left disconnected when that is ''. Returns rows {name, switchId, switchMissing}.
function Set-TxAdapters($Settings, [string]$SwitchId, [bool]$Apply) {
    $known = Get-TxSwitchIds
    $rows = @()
    foreach ($a in @(Get-TxAdapters $Settings)) {
        $missing = ($a.switchId -ne '' -and -not $known.ContainsKey($a.switchId))
        if ($missing -and $Apply) {
            # Left with no switch, the connection is turned off too (EnabledState 3, as Disconnect-VMNetworkAdapter leaves it): an
            # enabled connection to no switch is one Hyper-V refuses to register on a host that has no switch at all.
            if ($SwitchId -ne '') { $a.setting.HostResource = @(Get-TxSwitchRef $SwitchId); $a.setting.EnabledState = [uint16]2 } else { $a.setting.HostResource = @(); $a.setting.EnabledState = [uint16]3 }
            Set-TxResource $a.setting
        }
        $rows += [pscustomobject][ordered]@{ name = $a.name; switchId = $a.switchId; switchMissing = $missing }
    }
    return @($rows)
}
# Imports a configuration file as a planned VM (nothing is registered). $NewId asks Hyper-V for a new identifier. Returns the planned
# system, or stops with the refusal; a planned VM that Hyper-V made and this cannot name is never left unknown: the caller journals first.
function Import-TxPlanned([string]$Vmcx, [string]$Snapshots, [bool]$NewId) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $Vmcx; SnapshotFolder = $Snapshots; GenerateNewSystemIdentifier = $NewId } -ErrorAction Stop
    $w = Complete-TxCall $r 120
    if ($null -ne $w) {
        $why = [string]$w.text
        foreach ($i in @($w.items)) {
            $first = [string]$i.message
            if ($first -ne '') { $why = $first; break }
        }
        if ($why -eq '') { $why = 'Hyper-V could not read that virtual machine.' }
        Stop-With 'command_failed' $why
    }
    $planned = Get-Prop $r 'ImportedSystem'
    if ($null -eq $planned -or [string](Get-Prop $planned 'Name') -eq '') { Stop-With 'command_failed' 'Hyper-V did not say which planned virtual machine it made.' }
    $found = Get-TxSystem ([string]$planned.Name) 'Msvm_PlannedComputerSystem'
    if ($null -eq $found) { Stop-With 'command_failed' 'The planned virtual machine is not there.' }
    return $found
}
# Hyper-V's own check of a planned VM: the problems it lists, as {code, message, source}; none means it can be registered.
function Test-TxPlanned($Planned) {
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $Planned } -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -eq 0) { return @() }
    if ($rv -ne 4096) { Stop-ForCimCode $rv }
    $w = Wait-TxJob (Get-TxJobId $r) 120
    if (-not $w.done) { Stop-With 'command_failed' 'Hyper-V did not finish checking the virtual machine. Follow it in Tasks.' }
    if ($w.state -eq 7) { return @() }
    $items = @($w.items)
    if ($items.Count -eq 0) { $items = @([pscustomobject][ordered]@{ code = 0; message = [string]$w.text; source = '' }) }
    return $items
}
# The refusals of an import, in one place so the scripts and the steps say the same words.
function Get-TxBadDisk($Rows) {
    foreach ($row in @($Rows)) {
        if (@('missing', 'outside', 'in_use', 'not_a_disk', 'passthrough') -contains [string]$row.state) { return $row }
    }
    return $null
}
function Stop-TxDiskOutside($Row) {
    $what = [string]$Row.name
    if ($what -eq '') { $what = 'a disk' }
    Stop-With 'import_disk_outside' ('The configuration names a disk that is not in the folder you chose, or that another virtual machine uses (' + $what + '). Nothing was registered.')
}
function Stop-TxIncompatible([string]$Message) {
    if ($Message -eq '') { $Message = 'Hyper-V reports a problem with the configuration.' }
    Stop-With 'import_incompatible' $Message
}
function Stop-TxChanged {
    Stop-With 'import_changed' 'The virtual machine in that folder is not the one that was checked. Check it again.'
}
# ==== end of the shared block ====

# ---- helpers of the steps ----
function Get-TxOutputValue($E, [string]$Kind) {
    $value = ''
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq $Kind -and [string]$o.state -ne 'gone') { $value = [string]$o.value }
    }
    return $value
}
function Set-TxOutputsGone($E, [string]$Kind) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -eq $Kind) { Set-Prop $o 'state' 'gone' }
    }
}
function Get-TxParam($E, [string]$Name) {
    return [string](Get-Prop $E.params $Name)
}

# ======================================================================================================================
# kind write: vm_export and checkpoint_export. Steps job (writes into a staging folder), promote (moves the finished export to its name).
# Hyper-V's ExportSystemDefinition job writes the export; this file starts it and the runner watches it. Nothing cancels it.
# ======================================================================================================================
function Get-TxStage($E) {
    return (Join-Path (Get-TxParam $E 'path') ('.easyrmm-partial-' + ([string]$E.opId).Substring(0, 8)))
}
function Get-TxCheckpointSetting([string]$Id) {
    $want = ('Microsoft:' + $Id).ToLowerInvariant()
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemSettingData)) {
        if (([string]$s.InstanceID).ToLowerInvariant() -eq $want) { return $s }
    }
    return $null
}
function Invoke-Step-write-job($E, $Step, $X) {
    $folder = Get-TxParam $E 'path'
    if ((Get-PathReason $folder) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { Stop-With 'not_found' 'The export folder is not there any more.' }
    $stage = Get-TxStage $E
    # A step started again writes into a folder of its own: what an earlier try left is a leftover, never reused.
    $into = Join-Path $stage ('a' + [string]$Step.attempt)
    $null = Add-OpOutput $E 'stagingFolder' $stage 0 $true $null
    $null = Save-OpEntry $E $false
    $null = [System.IO.Directory]::CreateDirectory($into)
    $vmId = ConvertTo-GuidText (Get-TxParam $E 'vmId')
    $sys = Get-TxSystem $vmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $props = @{ CopySnapshotConfiguration = [byte]1; CopyVmRuntimeInformation = $true; CopyVmStorage = $true; CreateVmExportSubdirectory = $true; CaptureLiveState = [byte]0 }
    if ([string]$E.action -eq 'checkpoint_export') {
        $ck = Get-TxCheckpointSetting (Get-TxParam $E 'checkpointId')
        if ($null -eq $ck) { Stop-With 'not_found' 'The checkpoint was not found.' }
        $props.CopySnapshotConfiguration = [byte]2
        $props.SnapshotVirtualSystem = ('Msvm_VirtualSystemSettingData.InstanceID="' + [string]$ck.InstanceID + '"')
    } else {
        # A running or paused VM is exported with its state captured while it keeps running (CaptureLiveState 1; 0 fails for a running VM).
        $vm = Hyper-V\Get-VM -Id ([guid]$vmId) -ErrorAction SilentlyContinue
        if ($null -ne $vm) {
            $state = ConvertTo-EnumText $vm.State
            if ($state -eq 'running' -or $state -eq 'paused') { $props.CaptureLiveState = [byte]1 }
        }
    }
    $sd = New-CimInstance -ClientOnly -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemExportSettingData -Property $props
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName ExportSystemDefinition -Arguments @{ ComputerSystem = $sys; ExportDirectory = $into; ExportSettingData = (ConvertTo-TxCimText $sd) } -ErrorAction Stop
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
# The folder Hyper-V made inside the staging try that holds the finished export.
function Get-TxExported($E) {
    $job = @($E.steps)[0]
    $into = Join-Path (Get-TxStage $E) ('a' + [string]$job.attempt)
    $subs = @(Get-ChildItem -LiteralPath $into -Directory -ErrorAction SilentlyContinue)
    if ($subs.Count -eq 1) { return $subs[0] }
    return $null
}
function Test-Step-write-promote($E, $Step, $X) {
    $final = Get-TxOutputValue $E 'folder'
    if ($final -ne '' -and (Test-Path -LiteralPath $final -PathType Container) -and $null -eq (Get-TxExported $E)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-write-promote($E, $Step, $X) {
    $made = Get-TxExported $E
    if ($null -eq $made) { Stop-With 'command_failed' 'The finished export is not in the staging folder.' }
    $final = Join-Path (Get-TxParam $E 'path') ([string]$made.Name)
    if (Test-Path -LiteralPath $final) { Stop-With 'exists' 'A folder of that name appeared in the export folder, so nothing was moved. The finished export stays in the staging folder.' }
    # Journaled before it is written (it is the final name of the export).
    $null = Add-OpOutput $E 'folder' $final 1 $false $null
    $null = Save-OpEntry $E $false
    [System.IO.Directory]::Move([string]$made.FullName, $final)
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'stagingFolder') { Set-Prop $o 'state' 'promoted' } }
    $stage = Get-TxStage $E
    $job = @($E.steps)[0]
    $null = Remove-FolderIfEmpty (Join-Path $stage ('a' + [string]$job.attempt))
    $null = Remove-FolderIfEmpty $stage
    return @{ done = $true }
}
# Roll back: the staging folder and what a try wrote into it, through Remove-FileSafely only. The export that was moved to its name stays.
function Undo-delete_staged($E, $Step, $Ids) {
    $stage = Get-TxStage $E
    if (-not (Test-Path -LiteralPath $stage -PathType Container)) { return }
    if ((Get-PathReason $stage $true) -ne '') { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $stage -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        $r = Remove-FileSafely ([string]$f.FullName) $Ids
        if (-not $r.ok -and [string]$r.reason -ne 'missing') { Stop-With 'command_failed' ('A file of the staging folder was kept: ' + [string]$r.reason + '.') }
    }
    foreach ($d in @(Get-ChildItem -LiteralPath $stage -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending)) {
        $null = Remove-FolderIfEmpty ([string]$d.FullName)
    }
    $null = Remove-FolderIfEmpty $stage
}
function Get-Safe-write($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    if ($name -eq 'promote') {
        return [pscustomobject]@{ code = 'write.promote'; text = 'The export is complete, in the staging folder, and is moved to its final name next. Resume finishes the move; Roll back deletes the staged export.' }
    }
    return [pscustomobject]@{ code = 'write.staged'; text = 'The export may be partly written in the staging folder. Resume writes it again; Roll back deletes the partial export.' }
}

# ======================================================================================================================
# kind storage_move: vm_move_storage. One step, move: Hyper-V's storage migration to this host, started and then watched.
# The virtual machine is not changed until Hyper-V says the move is done. Both folders are recorded before anything is written.
# ======================================================================================================================
function Get-TxMigrationSettings([int]$Type) {
    foreach ($i in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationSettingData)) {
        if ([int]$i.MigrationType -eq $Type) { return $i }
    }
    return $null
}
# Whether the VM already is where the move was to put it: the configuration root and every disk under the destination.
function Test-TxMoved([string]$VmId, [string]$Dest) {
    $sys = Get-TxSystem $VmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { return $false }
    $settings = Get-TxSettings $sys
    if ($null -eq $settings) { return $false }
    if (-not ([string]$settings.ConfigurationDataRoot).TrimEnd('\').Equals($Dest.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { return $false }
    foreach ($d in @(Get-TxDisks $settings)) {
        if ($d.kind -eq 'disk' -and -not (Test-TxInside $d.path $Dest)) { return $false }
    }
    return $true
}
function Invoke-Step-storage_move-move($E, $Step, $X) {
    $dest = Get-TxParam $E 'path'
    if ((Get-PathReason $dest) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    $vmId = ConvertTo-GuidText (Get-TxParam $E 'vmId')
    $sys = Get-TxSystem $vmId 'Msvm_ComputerSystem'
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $settings = Get-TxSettings $sys
    $source = [string]$settings.ConfigurationDataRoot
    # Both folders are leftover candidates (the source keeps what the move did not take; the target holds a half move). The host's two
    # default folders are never offered.
    $defaults = @()
    $h = Hyper-V\Get-VMHost
    foreach ($f in @([string]$h.VirtualMachinePath, [string]$h.VirtualHardDiskPath)) { if ($f -ne '') { $defaults += $f.TrimEnd('\').ToLowerInvariant() } }
    if ($source -ne '' -and $defaults -notcontains $source.TrimEnd('\').ToLowerInvariant()) { $null = Add-OpOutput $E 'folder' $source 0 $true $null }
    $null = Add-OpOutput $E 'folder' $dest 0 $true $null
    $null = Save-OpEntry $E $false
    $disks = Join-Path $dest 'Virtual Hard Disks'
    $null = [System.IO.Directory]::CreateDirectory($disks)
    $used = @{}
    $res = @()
    foreach ($a in @(Get-TxDisks $settings)) {
        if ($a.kind -ne 'disk') { continue }
        $leaf = [System.IO.Path]::GetFileName($a.path)
        $try = 1
        while ($used.ContainsKey($leaf.ToLowerInvariant())) {
            $try++
            $leaf = [System.IO.Path]::GetFileNameWithoutExtension($a.path) + '_' + [string]$try + [System.IO.Path]::GetExtension($a.path)
        }
        $used[$leaf.ToLowerInvariant()] = $true
        $a.setting.HostResource = @((Join-Path $disks $leaf))
        $res += (ConvertTo-TxCimText $a.setting)
    }
    $settings.ConfigurationDataRoot = $dest
    $settings.SnapshotDataRoot = $dest
    $settings.SwapFileDataRoot = $dest
    $settings.GuestStateDataRoot = $dest
    $ms = Get-TxMigrationSettings 32769
    if ($null -eq $ms) { Stop-With 'not_supported' 'This version of Hyper-V cannot move a virtual machine''s storage this way.' }
    $mig = @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemMigrationService)[0]
    $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments @{ ComputerSystem = $sys; MigrationSettingData = (ConvertTo-TxCimText $ms); NewSystemSettingData = (ConvertTo-TxCimText $settings); NewResourceSettingData = $res } -ErrorAction Stop
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
function Test-Step-storage_move-move($E, $Step, $X) {
    if (Test-TxMoved (ConvertTo-GuidText (Get-TxParam $E 'vmId')) (Get-TxParam $E 'path')) { return 'done' }
    return 'notdone'
}
function Get-Safe-storage_move($E, $Step = $null, $X = $null) {
    return [pscustomobject]@{ code = 'storage_move.move'; text = 'The virtual machine is not changed until Hyper-V reports the move done: its files are in the old folder or in the new one. Resume looks at which, and finishes the move if it is not yet done.' }
}

# ======================================================================================================================
# kind import: vm_import. Steps define (a planned VM from the configuration), check_disks, adapters, realize.
# ======================================================================================================================
function Get-TxPlannedOf($E) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -eq '') { Stop-With 'not_found' 'There is no planned virtual machine for this import.' }
    $planned = Get-TxSystem $id 'Msvm_PlannedComputerSystem'
    if ($null -eq $planned) { Stop-With 'not_found' 'The planned virtual machine is not there any more.' }
    return $planned
}
function Test-Step-import-define($E, $Step, $X) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -ne '' -and $null -ne (Get-TxSystem $id 'Msvm_PlannedComputerSystem')) { return 'done' }
    return 'notdone'
}
function Invoke-Step-import-define($E, $Step, $X) {
    $vmcx = Get-TxParam $E 'vmcx'
    $root = Get-TxParam $E 'root'
    if ((Get-PathReason $vmcx) -ne '' -or (Get-PathReason $root) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    if (-not (Test-Path -LiteralPath $vmcx -PathType Leaf)) { Stop-With 'not_found' 'The configuration file is not there any more.' }
    $newId = ((Get-TxParam $E 'mode') -eq 'newId')
    # A kept ID is the configuration file's name, so the planned VM is journaled before it exists. A new ID is known only once it does.
    $expect = ''
    if (-not $newId) {
        $g = [guid]::Empty
        if ([guid]::TryParse([System.IO.Path]::GetFileNameWithoutExtension($vmcx), [ref]$g)) { $expect = $g.ToString() }
    }
    if ($expect -ne '') {
        $null = Add-OpOutput $E 'plannedVm' $expect 0 $true $null
        $null = Save-OpEntry $E $false
    }
    $planned = Import-TxPlanned $vmcx (Join-Path $root 'Snapshots') $newId
    $id = ConvertTo-GuidText ([string]$planned.Name)
    if ($id -ne $expect) {
        $null = Add-OpOutput $E 'plannedVm' $id 0 $true $null
        $null = Save-OpEntry $E $false
    }
    if (-not ([string]$planned.ElementName).Equals((Get-TxParam $E 'vmName'), [StringComparison]::Ordinal)) {
        if (Remove-TxPlanned $id) { Set-TxOutputsGone $E 'plannedVm' }
        Stop-TxChanged
    }
    return @{ done = $true }
}
function Invoke-Step-import-check_disks($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $id = ConvertTo-GuidText ([string]$planned.Name)
    $root = Get-TxParam $E 'root'
    $settings = Get-TxSettings $planned
    $fu = Get-VmFileUse @($root)
    $bad = Get-TxBadDisk (Resolve-TxDisks $settings $root $fu $id $false)
    if ($null -ne $bad) {
        # A configuration that names a disk outside the folder is never used: the planned VM is destroyed, nothing is registered.
        if (Remove-TxPlanned $id) { Set-TxOutputsGone $E 'plannedVm' }
        Stop-TxDiskOutside $bad
    }
    $null = Resolve-TxDisks $settings $root $fu $id $true
    return @{ done = $true }
}
function Invoke-Step-import-adapters($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $settings = Get-TxSettings $planned
    $null = Set-TxAdapters $settings (Get-TxParam $E 'switchId') $true
    return @{ done = $true }
}
function Test-Step-import-realize($E, $Step, $X) {
    $id = Get-TxOutputValue $E 'plannedVm'
    if ($id -ne '' -and $null -ne (Get-TxSystem $id 'Msvm_ComputerSystem') -and $null -eq (Get-TxSystem $id 'Msvm_PlannedComputerSystem')) { return 'done' }
    return 'notdone'
}
function Invoke-Step-import-realize($E, $Step, $X) {
    $planned = Get-TxPlannedOf $E
    $id = ConvertTo-GuidText ([string]$planned.Name)
    $items = @(Test-TxPlanned $planned)
    if ($items.Count -gt 0) { Stop-TxIncompatible ([string]$items[0].message) }
    $null = Add-OpOutput $E 'vm' $id 3 $false $null
    $null = Save-OpEntry $E $false
    $r = Invoke-CimMethod -InputObject (Get-TxService) -MethodName RealizePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    if ([int]$r.ReturnValue -eq 0) { return @{ done = $true } }
    if ([int]$r.ReturnValue -ne 4096) { Stop-ForCimCode ([int]$r.ReturnValue) }
    return @{ jobId = (Get-TxJobId $r); jobKind = 'vmms' }
}
# Roll back: the planned VM is destroyed (only a planned VM, by its ID). A virtual machine that was realized is never touched.
function Undo-destroy_planned($E, $Step, $Ids) {
    foreach ($o in @($E.outputs)) {
        if ([string]$o.kind -ne 'plannedVm' -or [string]$o.state -eq 'gone') { continue }
        if (Remove-TxPlanned ([string]$o.value)) { Set-Prop $o 'state' 'gone' } else { Stop-With 'command_failed' 'Hyper-V could not remove the planned virtual machine.' }
    }
}
function Get-Safe-import($E, $Step = $null, $X = $null) {
    $name = ''
    if ($null -ne $Step) { $name = [string]$Step.name }
    $text = 'Nothing is registered. A planned (unregistered) virtual machine may exist: Resume makes it again, Roll back removes it.'
    if ($name -eq 'check_disks') { $text = 'Nothing is registered. A planned virtual machine exists, and its disks are being checked. Resume goes on; Roll back removes it.' }
    if ($name -eq 'adapters') { $text = 'Nothing is registered. A planned virtual machine exists with its disks checked, and its network adapters are being set. Resume goes on; Roll back removes it.' }
    if ($name -eq 'realize') { $text = 'The virtual machine is being registered. Resume checks whether it is and finishes; Roll back removes the planned virtual machine if it is not registered yet.' }
    return [pscustomobject]@{ code = 'import.' + $name; text = $text }
}
