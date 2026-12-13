# The steps of the checkpoint operations (ADR-0099 section 1b.5, contract section 6.6), run by the Hyper-V runner on the host.
#   kind job    (checkpoint_create: job, name | checkpoint_delete: job)
#   kind apply  (checkpoint_apply: checkpoint, turn_off, apply)
# Every step is atomic: a VMMS job the runner reads by its ID, or one change whose effect a Test-Step can see. Nothing here cancels a job and
# nothing deletes a checkpoint but the delete action's own job. Checkpoints are found by ID.
# The runner's own functions and hvlib's are in scope; this file defines only what is named below.

function Get-CkStepVm($E) {
    return (Get-TargetVm ([string]$E.params.vmId) '')
}
function Get-CkStepSystem($Vm) {
    $id = ConvertTo-GuidText $Vm.Id
    $found = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "Caption='Virtual Machine'" | Where-Object { ([string]$_.Name).ToLowerInvariant() -eq $id })
    if ($found.Count -ne 1) { Stop-With 'not_found' 'The virtual machine was not found.' }
    return $found[0]
}
# The settings object of a checkpoint (a checkpoint's ID is the GUID at the end of its settings' InstanceID).
function Get-CkStepSettings([string]$Id) {
    $want = ConvertTo-GuidText $Id
    $found = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -Filter "VirtualSystemType LIKE 'Microsoft:Hyper-V:Snapshot:%'" | Where-Object { ([string]$_.InstanceID).Split(':')[-1].ToLowerInvariant() -eq $want })
    if ($found.Count -ne 1) { Stop-With 'not_found' 'The checkpoint was not found.' }
    return $found[0]
}
# The checkpoint the machine is at now (the parent of its realized settings), as a GUID text, or '' for none. Read from the settings object
# the apply wrote: Get-VM's ParentCheckpointId can stay at the old value for a long time after the apply job ended (seen up to 15 seconds
# and more, until something else lists the checkpoints), where the settings object shows the new one at once.
function Get-CkStepNow($Vm) {
    $id = ConvertTo-GuidText $Vm.Id
    $found = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSettingData -Filter "ConfigurationID='$id' AND VirtualSystemType='Microsoft:Hyper-V:System:Realized'")
    if ($found.Count -ne 1 -or $null -eq $found[0].Parent) { return '' }
    $p = $found[0].Parent
    $text = [string]$p
    if ($p -is [Microsoft.Management.Infrastructure.CimInstance]) { $text = [string]$p.InstanceID }
    $m = [regex]::Match($text, 'Microsoft:([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})')
    if (-not $m.Success) { return '' }
    return (ConvertTo-GuidText $m.Groups[1].Value)
}
function Get-CkStepService {
    $svc = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_VirtualSystemSnapshotService)
    if ($svc.Count -lt 1) { Stop-With 'not_supported' 'This Hyper-V version has no checkpoint service.' }
    return $svc[0]
}
function Get-CkStepIds($Vm) {
    return @(Hyper-V\Get-VMSnapshot -VM $Vm -ErrorAction SilentlyContinue | ForEach-Object { ConvertTo-GuidText $_.Id })
}
# The checkpoints that were not there when the step first ran: the ones this operation made.
function Get-CkStepNew($E, $Vm) {
    # An empty list is a list: a machine with no checkpoint before the job has every checkpoint it then has as new. (Get-Prop would hand an
    # empty array back as $null, so the property is looked at itself.)
    if ($null -eq $E.params.PSObject.Properties['beforeIds']) { return @() }
    $before = @($E.params.beforeIds | Where-Object { $null -ne $_ })
    return @(Hyper-V\Get-VMSnapshot -VM $Vm -ErrorAction SilentlyContinue | Where-Object { $before -notcontains (ConvertTo-GuidText $_.Id) } | Sort-Object -Property CreationTime -Descending)
}
# The new checkpoint, waited for: Hyper-V's job reports it done a moment (seen up to three seconds) before Get-VMSnapshot lists it.
function Wait-CkStepNew($E, $Vm, [int]$Seconds = 30) {
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $new = @(Get-CkStepNew $E $Vm)
        if ($new.Count -ge 1 -or [datetime]::UtcNow -ge $until) { return $new }
        Start-Sleep -Milliseconds 500
    }
}
function Start-CkStepCreate($E, $Vm) {
    Set-Prop $E.params 'beforeIds' @(Get-CkStepIds $Vm)
    $null = Save-OpEntry $E $false
    $r = Invoke-CimMethod -InputObject (Get-CkStepService) -MethodName CreateSnapshot -Arguments @{ AffectedSystem = (Get-CkStepSystem $Vm); SnapshotSettings = ''; SnapshotType = [uint16]2 } -ErrorAction Stop
    return (Get-JobResult $r)
}
function ConvertTo-CkStepResult($Res) {
    if ([string]$Res.jobId -ne '') { return @{ jobId = [string]$Res.jobId; jobKind = 'vmms' } }
    return @{ done = ($Res.done -eq $true) }
}
# The saved-current checkpoint of an apply is journaled as an output once it exists.
function Register-CkStepSaved($E, $Vm) {
    $made = @($E.steps | Where-Object { [string]$_.name -eq 'checkpoint' -and [string]$_.state -eq 'done' })
    $new = @(Get-CkStepNew $E $Vm)
    if ($new.Count -lt 1 -and $made.Count -gt 0) { $new = @(Wait-CkStepNew $E $Vm) }
    if ($new.Count -lt 1) { return }
    $id = ConvertTo-GuidText $new[0].Id
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'checkpoint' -and [string]$o.value -eq $id) { return } }
    $i = Add-OpOutput $E 'checkpoint' $id 0 $false $null
    $o = @($E.outputs)[$i]
    Set-Prop $o 'state' 'exists'
    $null = Save-OpEntry $E $false
}

# ---- kind job ----
function Invoke-Step-job-job($E, $Step, $X) {
    $vm = Get-CkStepVm $E
    if ([string]$E.action -eq 'checkpoint_create') { return (ConvertTo-CkStepResult (Start-CkStepCreate $E $vm)) }
    $id = [string]$E.params.checkpointId
    $cp = Get-TargetCheckpoint $id
    if ((ConvertTo-EnumText (Get-Prop $cp 'SnapshotType')) -like '*replica*') { Stop-With 'replica_checkpoint' 'This checkpoint belongs to Replica. Manage it there.' }
    $settings = Get-CkStepSettings $id
    $method = 'DestroySnapshot'
    $arg = 'AffectedSnapshot'
    if ((Get-Prop $E.params 'subtree') -eq $true) { $method = 'DestroySnapshotTree'; $arg = 'SnapshotSettingData' }
    $r = Invoke-CimMethod -InputObject (Get-CkStepService) -MethodName $method -Arguments @{ $arg = $settings } -ErrorAction Stop
    return (ConvertTo-CkStepResult (Get-JobResult $r))
}
function Test-Step-job-job($E, $Step, $X) {
    $vm = Get-CkStepVm $E
    if ([string]$E.action -eq 'checkpoint_create') {
        if (@(Get-CkStepNew $E $vm).Count -ge 1) { return 'done' }
        return 'notdone'
    }
    if (@(Get-CkStepIds $vm) -contains (ConvertTo-GuidText ([string]$E.params.checkpointId))) { return 'notdone' }
    return 'done'
}
# The name asked for is given to the checkpoint this operation made. When that one cannot be told from others (two were made at once),
# the name stays as Hyper-V made it: a name is never worth a wrong rename.
function Invoke-Step-job-name($E, $Step, $X) {
    $name = [string](Get-Prop $E.params 'name')
    if ($name -eq '') { return @{ skip = $true } }
    $vm = Get-CkStepVm $E
    $new = @(Wait-CkStepNew $E $vm)
    if ($new.Count -ne 1) { return @{ skip = $true } }
    $i = Add-OpOutput $E 'checkpoint' (ConvertTo-GuidText $new[0].Id) ([int]$Step.index) $false $null
    $o = @($E.outputs)[$i]
    Set-Prop $o 'state' 'exists'
    $null = Save-OpEntry $E $false
    try { Hyper-V\Rename-VMSnapshot -VMSnapshot $new[0] -NewName $name -ErrorAction Stop } catch { $null = $_ }
    return @{ done = $true }
}
function Test-Step-job-name($E, $Step, $X) { return 'notdone' }
function Get-Safe-job($E) {
    if ([string]$E.action -eq 'checkpoint_create') {
        return [pscustomobject]@{ code = 'job.create'; text = 'Hyper-V may have made the checkpoint. Resume looks for it and makes none twice; Roll back changes nothing.' }
    }
    return [pscustomobject]@{ code = 'job.delete'; text = 'Hyper-V may be deleting the checkpoint, and merging its disks, on its own. Nothing is canceled; Resume checks whether it is gone.' }
}

# ---- kind apply ----
function Invoke-Step-apply-checkpoint($E, $Step, $X) {
    if ((Get-Prop $E.params 'saveCurrent') -eq $false) { return @{ skip = $true } }
    return (ConvertTo-CkStepResult (Start-CkStepCreate $E (Get-CkStepVm $E)))
}
function Test-Step-apply-checkpoint($E, $Step, $X) {
    if (@(Get-CkStepNew $E (Get-CkStepVm $E)).Count -ge 1) { return 'done' }
    return 'notdone'
}
function Invoke-Step-apply-turn_off($E, $Step, $X) {
    $vm = Get-CkStepVm $E
    Register-CkStepSaved $E $vm
    if ((ConvertTo-EnumText $vm.State) -eq 'off') { return @{ skip = $true } }
    $res = Start-VmmsJob (Get-CkStepSystem $vm) 'RequestStateChange' @{ RequestedState = [uint16]3 }
    return (ConvertTo-CkStepResult $res)
}
function Test-Step-apply-turn_off($E, $Step, $X) {
    if ((ConvertTo-EnumText (Get-CkStepVm $E).State) -eq 'off') { return 'done' }
    return 'notdone'
}
function Invoke-Step-apply-apply($E, $Step, $X) {
    $vm = Get-CkStepVm $E
    Register-CkStepSaved $E $vm
    $id = [string]$E.params.checkpointId
    $cp = Get-TargetCheckpoint $id
    if ((ConvertTo-EnumText (Get-Prop $cp 'SnapshotType')) -like '*replica*') { Stop-With 'replica_checkpoint' 'This checkpoint belongs to Replica. Manage it there.' }
    $r = Invoke-CimMethod -InputObject (Get-CkStepService) -MethodName ApplySnapshot -Arguments @{ Snapshot = (Get-CkStepSettings $id) } -ErrorAction Stop
    return (ConvertTo-CkStepResult (Get-JobResult $r))
}
function Test-Step-apply-apply($E, $Step, $X) {
    if ((Get-CkStepNow (Get-CkStepVm $E)) -eq (ConvertTo-GuidText ([string]$E.params.checkpointId))) { return 'done' }
    return 'notdone'
}
# Roll back of an apply: the saved-current checkpoint is applied, and never deleted. It waits for Hyper-V's job at most 90 seconds and never
# cancels it; a second Roll back first looks whether the VM is already there.
function Undo-apply_saved($E, $Step, $Ids) {
    $vm = Get-CkStepVm $E
    $new = @(Get-CkStepNew $E $vm)
    if ($new.Count -lt 1) { return }
    $saved = ConvertTo-GuidText $new[0].Id
    if ((Get-CkStepNow $vm) -eq $saved) { return }
    if (Test-VmBusy $vm) { Stop-With 'vm_busy' 'Hyper-V is still working on this virtual machine. Roll back again when it is done.' }
    $r = Invoke-CimMethod -InputObject (Get-CkStepService) -MethodName ApplySnapshot -Arguments @{ Snapshot = (Get-CkStepSettings $saved) } -ErrorAction Stop
    $res = Get-JobResult $r
    if ([string]$res.jobId -eq '') { return }
    $until = [datetime]::UtcNow.AddSeconds(90)
    while ([datetime]::UtcNow -lt $until) {
        $info = Read-JobInfo ([string]$res.jobId)
        if ($info.found -and -not (Test-JobActive ([int]$info.jobState))) {
            if ([int]$info.jobState -eq 7 -and [int]$info.errorCode -eq 0) { return }
            Stop-With 'command_failed' 'Hyper-V could not go back to the saved checkpoint.'
        }
        Start-Sleep -Seconds 2
    }
    Stop-With 'command_failed' 'Hyper-V is still going back to the saved checkpoint. Roll back again when it is done.'
}
function Get-Safe-apply($E) {
    $state = @{}
    foreach ($s in @($E.steps)) { $state[[string]$s.name] = [string]$s.state }
    $off = ($state['turn_off'] -eq 'done' -or $state['turn_off'] -eq 'skipped')
    $saved = ($state['checkpoint'] -eq 'done')
    if ($state['apply'] -eq 'done') { return [pscustomobject]@{ code = 'apply.applied'; text = 'The virtual machine is back at the checkpoint.' } }
    if ($off -and ($saved -or $state['checkpoint'] -eq 'skipped')) {
        return [pscustomobject]@{ code = 'apply.off'; text = 'The virtual machine is off. Its state from before is in the saved checkpoint, when one was made. Resume goes back to the checkpoint; Roll back goes back to the saved state. Nothing is deleted.' }
    }
    if ($saved) { return [pscustomobject]@{ code = 'apply.saved'; text = 'The current state is saved in a new checkpoint and the virtual machine is not changed. Resume goes on; Roll back returns to the saved state. Nothing is deleted.' } }
    return [pscustomobject]@{ code = 'apply.start'; text = 'Nothing has been changed yet.' }
}
