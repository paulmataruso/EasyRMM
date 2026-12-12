# Cases for the Hyper-V checkpoint scripts (ADR-0099, WP-CK): the generated files in server/internal/winmod/hyperv/checkpoints/scripts,
# and the steps file the runner runs (checkpoints/src/steps.psm1). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1.
#
# A hosted runner has real Hyper-V and takes checkpoints of VMs that have no operating system, so every case runs against it. The steps
# are called as the runner calls them (Invoke-Step, then the VMMS job read by ID, then Test-Step) with the journal's write replaced by a
# stand-in that keeps the entry in memory: the journal and the runner themselves are proven by scripts/ci/test-hyperv-runner.ps1.

$ErrorActionPreference = 'Stop'

function New-CkVm([string]$Label) {
    return (Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder ('ck-' + $Label)))
}
function Invoke-Ck([string]$Action, $Vm, [hashtable]$Extra = @{}) {
    $q = @{ vmId = ([string]$Vm.Id); vmName = [string]$Vm.Name }
    foreach ($k in $Extra.Keys) { $q[$k] = $Extra[$k] }
    return (Invoke-HvScript 'checkpoints' $Action $q)
}
function Get-CkNames($Vm) { return @(Hyper-V\Get-VMSnapshot -VM (Hyper-V\Get-VM -Id $Vm.Id) | ForEach-Object { [string]$_.Name }) }

# --- the steps, driven as the runner drives them
function Import-CkSteps {
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    $path = Join-Path $repo 'server/internal/winmod/hyperv/checkpoints/src/steps.psm1'
    Import-Module -Name $path -Force -Global -DisableNameChecking
}
function New-CkEntry($Vm, [string]$Kind, [string]$Action, $Params, $StepDefs) {
    $list = @()
    $i = 0
    foreach ($d in $StepDefs) { $list += (New-OpStepObject $i $d); $i++ }
    $Params | Add-Member -NotePropertyName vmId -NotePropertyValue (ConvertTo-GuidText $Vm.Id) -Force
    return [pscustomobject][ordered]@{ opId = [guid]::NewGuid().ToString(); kind = $Kind; action = $Action; params = $Params; steps = @($list); outputs = @(); lastProgressAt = '' }
}
# Waits for the VMMS job a step started, reading it by ID, and says whether it ended at JobState 7 with ErrorCode 0.
function Wait-CkJob([string]$JobId) {
    $until = [datetime]::UtcNow.AddSeconds(180)
    while ([datetime]::UtcNow -lt $until) {
        $info = Read-JobInfo $JobId
        if (-not $info.found) { throw "the job $JobId cannot be found" }
        if (-not (Test-JobActive ([int]$info.jobState))) { return ([int]$info.jobState -eq 7 -and [int]$info.errorCode -eq 0) }
        Start-Sleep -Milliseconds 300
    }
    throw "the job $JobId did not end"
}
# Starts a step, follows its job and asks the step's own check: the three things the runner does for an atomic step.
function Invoke-CkStep($E, [string]$Name) {
    $step = @($E.steps | Where-Object { [string]$_.name -eq $Name })[0]
    $out = @(& ('Invoke-Step-' + $E.kind + '-' + $Name) $E $step $null)
    $r = $null
    if ($out.Count -gt 0) { $r = $out[$out.Count - 1] }
    if ($null -ne $r -and $r.ContainsKey('skip') -and $r.skip -eq $true) { Set-Prop $step 'state' 'skipped'; return 'skipped' }
    if ($null -ne $r -and $r.ContainsKey('done') -and $r.done -eq $true) { Set-Prop $step 'state' 'done'; return 'done' }
    if ($null -ne $r -and $r.ContainsKey('jobId') -and [string]$r.jobId -ne '') {
        if (-not (Wait-CkJob ([string]$r.jobId))) { throw "the job of step $Name did not complete" }
    }
    $seen = & ('Test-Step-' + $E.kind + '-' + $Name) $E $step $null
    if ($seen -eq 'done') { Set-Prop $step 'state' 'done' }
    return [string]$seen
}
function Use-CkSteps([scriptblock]$Body) {
    $orig = (Get-Item -Path Function:\Save-OpEntry).ScriptBlock
    function global:Save-OpEntry($E, [bool]$Progress) { return $E }
    try {
        Import-CkSteps
        & $Body
    } finally {
        Set-Item -Path Function:\global:Save-OpEntry -Value $orig
    }
}

# --- the list
Case 'list: a chain of three with two of the same name, the parent links, and Now' 'real' {
    $vm = New-CkVm 'list'
    $empty = Invoke-Ck 'checkpoint_list' $vm
    Check 'a VM with none lists none' @($empty.ok, $empty.data.total, $empty.data.now, $empty.data.truncated) @($true, 0, '', $false)
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'same'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'same'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'tip'
    $r = Invoke-Ck 'checkpoint_list' $vm
    Check 'ok' $r.ok $true
    $items = @($r.data.items)
    Check 'three checkpoints' $items.Count 3
    Check 'oldest first, duplicate names kept' @($items | ForEach-Object { $_.name }) @('same', 'same', 'tip')
    Check 'the first has no parent' $items[0].parentId ''
    Check 'the second hangs under the first' $items[1].parentId $items[0].id
    Check 'the third hangs under the second' $items[2].parentId $items[1].id
    Check 'Now is under the newest' $r.data.now $items[2].id
    Check-True 'the type is an enum name' ($items[0].type -match '^[a-z_]+$')
    Check-True 'the VM type is an enum name' ($r.data.checkpointType -match '^[a-z_]+$')
    Write-Host ("    SnapshotType seen on a checkpoint of a VM with no guest: {0}; the VM's CheckpointType: {1}" -f $items[0].type, $r.data.checkpointType)
    Check 'an unknown VM' (Get-HvCode (Invoke-HvScript 'checkpoints' 'checkpoint_list' @{ vmId = [guid]::NewGuid().ToString() })) 'not_found'
    Check 'a wildcard VM' (Get-HvCode (Invoke-HvScript 'checkpoints' 'checkpoint_list' @{ vmId = '*' })) 'not_found'
    Check 'no VM named' (Get-HvCode (Invoke-HvScript 'checkpoints' 'checkpoint_list' '{}')) 'invalid_params'
}

# --- rename
Case 'rename: by ID, and another VM''s checkpoint or a wildcard is not found' 'real' {
    $vm = New-CkVm 'ren'
    $other = New-CkVm 'ren2'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'a'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'a'
    Hyper-V\Checkpoint-VM -VM $other -SnapshotName 'b'
    $first = @(Hyper-V\Get-VMSnapshot -VM $vm | Sort-Object CreationTime)[0]
    $foreign = @(Hyper-V\Get-VMSnapshot -VM $other)[0]
    $r = Invoke-Ck 'checkpoint_rename' $vm @{ checkpointId = ([string]$first.Id); newName = 'before the upgrade' }
    Check 'ok' @($r.ok, $r.data.done) @($true, $true)
    Check 'the audit text has the old and new names' @($r.data.old, $r.data.new) @('{"name":"a"}', '{"name":"before the upgrade"}')
    Check 'only the one with that ID was renamed' (@(Get-CkNames $vm | Sort-Object)) @('a', 'before the upgrade')
    Check 'another VM''s checkpoint' (Get-HvCode (Invoke-Ck 'checkpoint_rename' $vm @{ checkpointId = ([string]$foreign.Id); newName = 'x' })) 'not_found'
    Check 'a wildcard' (Get-HvCode (Invoke-Ck 'checkpoint_rename' $vm @{ checkpointId = '*'; newName = 'x' })) 'not_found'
    Check 'the other VM was not touched' (Get-CkNames $other) @('b')
    Check 'a renamed VM' (Get-HvCode (Invoke-HvScript 'checkpoints' 'checkpoint_rename' @{ vmId = ([string]$vm.Id); vmName = 'another'; checkpointId = ([string]$first.Id); newName = 'x' })) 'vm_renamed'
}

# --- refusals before any journal entry
Case 'create, delete and apply refuse before they write anything: checkpoints off, a renamed checkpoint, a wildcard' 'real' {
    $vm = New-CkVm 'ref'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'keep'
    $cp = @(Hyper-V\Get-VMSnapshot -VM $vm)[0]
    $opId = [guid]::NewGuid().ToString()
    Check 'delete: the checkpoint was renamed' (Get-HvCode (Invoke-Ck 'checkpoint_delete' $vm @{ checkpointId = ([string]$cp.Id); checkpointName = 'other'; opId = $opId })) 'checkpoint_renamed'
    Check 'apply: the checkpoint was renamed' (Get-HvCode (Invoke-Ck 'checkpoint_apply' $vm @{ checkpointId = ([string]$cp.Id); checkpointName = 'other'; opId = $opId })) 'checkpoint_renamed'
    Check 'delete: a wildcard' (Get-HvCode (Invoke-Ck 'checkpoint_delete' $vm @{ checkpointId = '*'; checkpointName = 'keep'; opId = $opId })) 'not_found'
    Check 'nothing was started' (@(Get-OpSubKeyNames 'Ops' | Where-Object { $_ -eq $opId }).Count) 0
    Check 'the checkpoint is still there' (Get-CkNames $vm) @('keep')
    Hyper-V\Set-VM -VM $vm -CheckpointType Disabled
    Check 'create with checkpoints off' (Get-HvCode (Invoke-Ck 'checkpoint_create' $vm @{ opId = $opId })) 'checkpoints_disabled'
    Check 'apply with save-current and checkpoints off' (Get-HvCode (Invoke-Ck 'checkpoint_apply' $vm @{ checkpointId = ([string]$cp.Id); checkpointName = 'keep'; opId = $opId })) 'checkpoints_disabled'
    Check 'still nothing started' (@(Get-OpSubKeyNames 'Ops' | Where-Object { $_ -eq $opId }).Count) 0
}

# --- the create steps: one VMMS job and the name
Case 'create steps: the job makes one checkpoint, the name step names the new one and not another' 'real' {
    $vm = New-CkVm 'mk'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'older'
    Use-CkSteps {
        $e = New-CkEntry $vm 'job' 'checkpoint_create' ([pscustomobject]@{ name = 'EasyRMM 2026-12-12 10-30' }) @(@{ name = 'job'; title = 'Create'; atomic = $true; onFail = 'end' }, @{ name = 'name'; title = 'Name'; atomic = $true })
        Check 'the effect is not seen before' (& 'Test-Step-job-job' $e $e.steps[0] $null) 'notdone'
        Check 'the job step is done' (Invoke-CkStep $e 'job') 'done'
        Check 'two checkpoints now' @(Get-CkNames $vm).Count 2
        Check 'the name step ran' (Invoke-CkStep $e 'name') 'done'
        Check 'the new one has the name, the old one keeps its own' (@(Get-CkNames $vm | Sort-Object)) @('EasyRMM 2026-12-12 10-30', 'older')
        Check 'the new checkpoint is an output of the entry' (@($e.outputs | Where-Object { $_.kind -eq 'checkpoint' }).Count) 1
        $e2 = New-CkEntry $vm 'job' 'checkpoint_create' ([pscustomobject]@{ name = '' }) @(@{ name = 'job' }, @{ name = 'name' })
        Check 'no name is asked: the step is skipped' (Invoke-CkStep $e2 'name') 'skipped'
    }
}

# --- the delete steps
Case 'delete steps: one checkpoint goes and its child stays; a subtree goes with everything under it' 'real' {
    $vm = New-CkVm 'del'
    foreach ($n in 'a', 'b', 'c') { Hyper-V\Checkpoint-VM -VM $vm -SnapshotName $n }
    $byName = @{}
    foreach ($s in @(Hyper-V\Get-VMSnapshot -VM $vm)) { $byName[[string]$s.Name] = [string]$s.Id }
    Use-CkSteps {
        $one = New-CkEntry $vm 'job' 'checkpoint_delete' ([pscustomobject]@{ checkpointId = $byName['b']; subtree = $false }) @(@{ name = 'job'; title = 'Delete'; atomic = $true; onFail = 'end' })
        Check 'it is there before' (& 'Test-Step-job-job' $one $one.steps[0] $null) 'notdone'
        Check 'the delete job ends and the checkpoint is gone' (Invoke-CkStep $one 'job') 'done'
        Check 'the others stay' (@(Get-CkNames $vm | Sort-Object)) @('a', 'c')
        $tree = New-CkEntry $vm 'job' 'checkpoint_delete' ([pscustomobject]@{ checkpointId = $byName['a']; subtree = $true }) @(@{ name = 'job'; title = 'Delete'; atomic = $true; onFail = 'end' })
        Check 'the subtree is gone' (Invoke-CkStep $tree 'job') 'done'
        # the disk merge runs after the job: wait for the VM to finish it
        $until = [datetime]::UtcNow.AddSeconds(120)
        while (@(Get-CkNames $vm).Count -gt 0 -and [datetime]::UtcNow -lt $until) { Start-Sleep -Seconds 1 }
        Check 'no checkpoint is left' @(Get-CkNames $vm).Count 0
        $none = New-CkEntry $vm 'job' 'checkpoint_delete' ([pscustomobject]@{ checkpointId = $byName['a']; subtree = $false }) @(@{ name = 'job' })
        Check 'a checkpoint that is gone reads as done on a resume' (& 'Test-Step-job-job' $none $none.steps[0] $null) 'done'
    }
}

# --- the apply sequence: save current, turn off, apply; and Roll back
Case 'apply steps: the saved-current checkpoint is made, the VM goes back, and Roll back applies the saved one and deletes nothing' 'real' {
    $vm = New-CkVm 'app'
    Hyper-V\Set-VM -VM $vm -Notes 'one'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'target'
    $target = @(Hyper-V\Get-VMSnapshot -VM $vm)[0]
    Hyper-V\Set-VM -VM $vm -Notes 'two'
    Use-CkSteps {
        $defs = @(
            @{ name = 'checkpoint'; title = 'Save'; atomic = $true; onFail = 'end'; rollback = 'apply_saved' }
            @{ name = 'turn_off'; title = 'Off'; atomic = $true }
            @{ name = 'apply'; title = 'Apply'; atomic = $true }
        )
        $e = New-CkEntry $vm 'apply' 'checkpoint_apply' ([pscustomobject]@{ checkpointId = ([string]$target.Id); saveCurrent = $true }) $defs
        Check 'safe state before anything' (Get-Safe-apply $e).code 'apply.start'
        Check 'save current' (Invoke-CkStep $e 'checkpoint') 'done'
        Check 'the saved-current checkpoint exists beside the target' @(Get-CkNames $vm).Count 2
        Check 'safe state after the save' (Get-Safe-apply $e).code 'apply.saved'
        Check 'an off VM skips the turn off' (Invoke-CkStep $e 'turn_off') 'skipped'
        Check 'the apply step is done' (Invoke-CkStep $e 'apply') 'done'
        Check 'the VM is back at the checkpoint' (Hyper-V\Get-VM -Id $vm.Id).Notes 'one'
        Check 'Now is the target' (ConvertTo-GuidText (Hyper-V\Get-VM -Id $vm.Id).ParentCheckpointId) (ConvertTo-GuidText $target.Id)
        Check 'safe state after the apply' (Get-Safe-apply $e).code 'apply.applied'
        Check 'the saved-current checkpoint is an output' (@($e.outputs | Where-Object { $_.kind -eq 'checkpoint' }).Count) 1
        # Roll back: the saved checkpoint is applied, and nothing is deleted
        Undo-apply_saved $e $e.steps[0] $null
        Check 'rolled back to the state saved before' (Hyper-V\Get-VM -Id $vm.Id).Notes 'two'
        Check 'no checkpoint was deleted' @(Get-CkNames $vm).Count 2
        Undo-apply_saved $e $e.steps[0] $null
        Check 'a second roll back changes nothing' (Hyper-V\Get-VM -Id $vm.Id).Notes 'two'
    }
}
Case 'apply steps on a running VM: the VM is turned off by the sequence, and saveCurrent off makes no checkpoint' 'real' {
    $vm = New-CkVm 'run'
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'target'
    $target = @(Hyper-V\Get-VMSnapshot -VM $vm)[0]
    Hyper-V\Start-VM -VM $vm
    Use-CkSteps {
        $defs = @(@{ name = 'checkpoint'; title = 'Save'; atomic = $true; onFail = 'end'; rollback = 'apply_saved' }, @{ name = 'turn_off'; title = 'Off'; atomic = $true }, @{ name = 'apply'; title = 'Apply'; atomic = $true })
        $e = New-CkEntry $vm 'apply' 'checkpoint_apply' ([pscustomobject]@{ checkpointId = ([string]$target.Id); saveCurrent = $false }) $defs
        Check 'saveCurrent off skips the save' (Invoke-CkStep $e 'checkpoint') 'skipped'
        Check 'the running VM is turned off' (Invoke-CkStep $e 'turn_off') 'done'
        Check 'it is off' (ConvertTo-EnumText (Hyper-V\Get-VM -Id $vm.Id).State) 'off'
        Check 'the apply step is done' (Invoke-CkStep $e 'apply') 'done'
        Check 'no second checkpoint was made' @(Get-CkNames $vm).Count 1
        Check 'safe state: applied' (Get-Safe-apply $e).code 'apply.applied'
        Undo-apply_saved $e $e.steps[0] $null
        Check 'Roll back with nothing saved changes nothing' @(Get-CkNames $vm).Count 1
    }
}
