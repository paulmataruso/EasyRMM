# Cases for the Hyper-V lifecycle scripts (ADR-0099, sections 4 and 5.2): the generated files in
# server/internal/winmod/hyperv/lifecycle/scripts, run with their parameters on standard input through Invoke-HvScript
# (harness.ps1). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# A hosted runner has real Hyper-V and starts VMs that have no operating system, so every state change runs against it:
# start, turn off, save, pause, resume and reset, and a delete of a private differencing chain whose parent another VM also
# uses. A VM with no OS has no running integration services, so shut down and restart answer no_integration there. The
# stand-ins cover only what a runner cannot show: a clustered VM, and an integration service the stand-in can switch off.

$ErrorActionPreference = 'Stop'

function New-LcVm([string]$Label, [string]$Dir) {
    return (Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $Dir)
}
function Get-LcState($Vm) {
    return (ConvertTo-EnumText (Hyper-V\Get-VM -Id $Vm.Id -ErrorAction Stop).State)
}
function Invoke-Lc([string]$Action, $Vm, [hashtable]$Extra = @{}) {
    $q = @{ vmId = ([string]$Vm.Id); vmName = [string]$Vm.Name }
    foreach ($k in $Extra.Keys) { $q[$k] = $Extra[$k] }
    return (Invoke-HvScript 'lifecycle' $Action $q)
}
# The result must be ok and its row must carry the state; the VM itself must be in it.
function Assert-LcOk([string]$Step, $R, $Vm, [string]$State) {
    if ($R.ok -ne $true) { throw "$Step refused: $($R.error.code): $($R.error.message)" }
    Check "$Step done" $R.data.done $true
    Check "$Step row state" $R.data.row.state $State
    Check "$Step VM state" (Get-LcState $Vm) $State
}
function Assert-LcRefused([string]$Step, $R, [string]$Code) {
    Check "$Step code" (Get-HvCode $R) $Code
}
$lcShutdownId = '9F8233AC-BE49-4C79-8EE3-E7E1985B2077'

# --- refusals that make no change (both backends)
Case 'a refusal before any change: wrong state, a name that is a wildcard, a renamed VM and a request without a VM' 'hyperv' {
    $dir = New-HvFolder 'lc-ref'
    $vm = New-LcVm 'ref' $dir
    Hyper-V\Start-VM -VM $vm
    Assert-LcRefused 'start on a running VM' (Invoke-Lc 'vm_start' $vm) 'vm_state'
    Assert-LcRefused 'resume on a running VM' (Invoke-Lc 'vm_resume' $vm) 'vm_state'
    Assert-LcRefused 'delete on a running VM' (Invoke-Lc 'vm_delete' $vm @{ deleteFiles = $true }) 'vm_running'
    Check 'the VM was not changed' (Get-LcState $vm) 'running'
    Assert-LcRefused 'a wildcard in the ID' (Invoke-HvScript 'lifecycle' 'vm_turn_off' @{ vmId = '*'; vmName = [string]$vm.Name }) 'not_found'
    Assert-LcRefused 'a renamed VM' (Invoke-HvScript 'lifecycle' 'vm_turn_off' @{ vmId = ([string]$vm.Id); vmName = 'another name' }) 'vm_renamed'
    Assert-LcRefused 'no VM named' (Invoke-HvScript 'lifecycle' 'vm_turn_off' '{}') 'invalid_params'
    Check 'the VM was still not changed' (Get-LcState $vm) 'running'
}

# --- state changes on real VMs that have no operating system
Case 'start: off to running, and the row says so' 'real' {
    $vm = New-LcVm 'start' (New-HvFolder 'lc-start')
    Assert-LcOk 'start' (Invoke-Lc 'vm_start' $vm) $vm 'running'
}
Case 'turn off: running to off, and a paused VM can be turned off' 'real' {
    $vm = New-LcVm 'off' (New-HvFolder 'lc-off')
    Hyper-V\Start-VM -VM $vm
    Assert-LcOk 'turn off' (Invoke-Lc 'vm_turn_off' $vm) $vm 'off'
    Assert-LcRefused 'turn off an off VM' (Invoke-Lc 'vm_turn_off' $vm) 'vm_state'
    Hyper-V\Start-VM -VM $vm
    Assert-LcOk 'pause' (Invoke-Lc 'vm_pause' $vm) $vm 'paused'
    Assert-LcOk 'turn off a paused VM' (Invoke-Lc 'vm_turn_off' $vm) $vm 'off'
}
Case 'pause and resume: running to paused and back' 'real' {
    $vm = New-LcVm 'pause' (New-HvFolder 'lc-pause')
    Assert-LcRefused 'pause an off VM' (Invoke-Lc 'vm_pause' $vm) 'vm_state'
    Hyper-V\Start-VM -VM $vm
    Assert-LcOk 'pause' (Invoke-Lc 'vm_pause' $vm) $vm 'paused'
    Assert-LcRefused 'pause a paused VM' (Invoke-Lc 'vm_pause' $vm) 'vm_state'
    Assert-LcOk 'resume' (Invoke-Lc 'vm_resume' $vm) $vm 'running'
}
Case 'save and start: a saved VM starts again' 'real' {
    $vm = New-LcVm 'save' (New-HvFolder 'lc-save')
    Assert-LcRefused 'save an off VM' (Invoke-Lc 'vm_save' $vm) 'vm_state'
    Hyper-V\Start-VM -VM $vm
    Assert-LcOk 'save' (Invoke-Lc 'vm_save' $vm) $vm 'saved'
    Assert-LcOk 'start from saved' (Invoke-Lc 'vm_start' $vm) $vm 'running'
    Assert-LcOk 'pause' (Invoke-Lc 'vm_pause' $vm) $vm 'paused'
    Assert-LcOk 'save a paused VM' (Invoke-Lc 'vm_save' $vm) $vm 'saved'
}
Case 'reset: a running VM stays running' 'real' {
    $vm = New-LcVm 'reset' (New-HvFolder 'lc-reset')
    Assert-LcRefused 'reset an off VM' (Invoke-Lc 'vm_reset' $vm) 'vm_state'
    Hyper-V\Start-VM -VM $vm
    Assert-LcOk 'reset' (Invoke-Lc 'vm_reset' $vm) $vm 'running'
}
Case 'shut down and restart on a VM with no operating system give no_integration and leave it running' 'real' {
    $vm = New-LcVm 'noint' (New-HvFolder 'lc-noint')
    Hyper-V\Start-VM -VM $vm
    Start-Sleep -Seconds 2
    Assert-LcRefused 'shut down' (Invoke-Lc 'vm_shutdown' $vm) 'no_integration'
    Assert-LcRefused 'restart' (Invoke-Lc 'vm_restart' $vm) 'no_integration'
    Check 'the VM was not touched' (Get-LcState $vm) 'running'
}

# --- the Shutdown service, on the stand-in (the real one cannot be made to answer without a guest)
Case 'shut down and restart with the Shutdown service disabled or not answering give no_integration and change nothing' 'standin' {
    foreach ($mode in 'disabled', 'degraded', 'missing') {
        $vm = New-LcVm 'sd' (New-HvFolder 'lc-sd')
        Hyper-V\Start-VM -VM $vm
        $svc = @($vm.Services | Where-Object { $_.Name -eq 'Shutdown' })[0]
        $svc.Id = "Microsoft:$($vm.Id)\$lcShutdownId"
        if ($mode -eq 'disabled') { $svc.Enabled = $false }
        if ($mode -eq 'degraded') { $svc.PrimaryOperationalStatus = [Microsoft.HyperV.PowerShell.VMIntegrationComponentOperationalStatus]::Degraded }
        if ($mode -eq 'missing') { $vm.Services = @($vm.Services | Where-Object { $_.Name -ne 'Shutdown' }) }
        Assert-LcRefused "shut down, service $mode" (Invoke-Lc 'vm_shutdown' $vm) 'no_integration'
        Assert-LcRefused "restart, service $mode" (Invoke-Lc 'vm_restart' $vm) 'no_integration'
        Check "the VM is untouched, service $mode" (Get-LcState $vm) 'running'
    }
}

# --- a clustered VM is refused by every action, with no change
Case 'a clustered VM is refused by every lifecycle script and nothing changes' 'standin' {
    $vm = New-LcVm 'cl' (New-HvFolder 'lc-cl')
    $vm.IsClustered = $true
    foreach ($a in 'vm_start', 'vm_save', 'vm_pause', 'vm_resume', 'vm_shutdown', 'vm_restart', 'vm_turn_off', 'vm_reset', 'vm_delete', 'vm_remove_old_copy') {
        Assert-LcRefused $a (Invoke-Lc $a $vm @{ deleteFiles = $true }) 'clustered_vm'
    }
    Check 'the VM is still there and off' (Get-LcState $vm) 'off'
}

# --- delete
# A VM with a private chain (its own differencing disk, and a checkpoint's disk on top of it) on a parent that a second VM also
# uses, and an attached ISO. Only the private chain may go; the shared parent and the ISO stay.
Case 'delete with files removes the private differencing chain and keeps the shared parent, the other VM and the ISO' 'real' {
    $tpl = New-HvFolder 'lc-tpl'
    $isoDir = New-HvFolder 'lc-iso'
    $dir = New-HvFolder 'lc-del'
    $base = Join-Path $tpl 'base.vhdx'
    $iso = Join-Path $isoDir 'setup.iso'
    $null = Hyper-V\New-VHD -Path $base -SizeBytes 64MB -Dynamic
    [IO.File]::WriteAllBytes($iso, (New-Object byte[] (1MB)))
    $vm = New-LcVm 'del' $dir
    $other = New-LcVm 'delother' $dir
    $own = Join-Path $vm.Path 'Virtual Hard Disks\own.vhdx'
    $theirs = Join-Path $other.Path 'Virtual Hard Disks\theirs.vhdx'
    foreach ($f in $own, $theirs) { $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f) }
    $null = Hyper-V\New-VHD -Path $own -ParentPath $base -Differencing
    $null = Hyper-V\New-VHD -Path $theirs -ParentPath $base -Differencing
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $own
    Hyper-V\Add-VMHardDiskDrive -VM $other -Path $theirs
    Hyper-V\Add-VMDvdDrive -VM $vm -Path $iso
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'lc-before'
    $live = [string]@((Hyper-V\Get-VM -Id $vm.Id).HardDrives)[0].Path
    Check-True 'the VM now reads through the checkpoint''s differencing disk' ($live -like '*.avhdx' -and $live -ne $own)
    Check-True 'the checkpoint disk exists' (Test-Path -LiteralPath $live)
    $root = [string]$vm.Path

    $delOp = [guid]::NewGuid().ToString()
    $r = Invoke-Lc 'vm_delete' $vm @{ deleteFiles = $true; _registeredVmIds = @(); opId = $delOp }
    if ($r.ok -ne $true) { throw "delete refused: $($r.error.code): $($r.error.message)" }
    Write-Host ('    delete answered: ' + (ConvertTo-Json -InputObject $r.data -Compress -Depth 6))
    Check 'the VM is gone' @(Hyper-V\Get-VM -Id $vm.Id -ErrorAction SilentlyContinue).Count 0
    Check-True 'the other VM is still there' ($null -ne (Hyper-V\Get-VM -Id $other.Id))
    Check 'its own disk is gone' (Test-Path -LiteralPath $own) $false
    Check 'the checkpoint disk is gone' (Test-Path -LiteralPath $live) $false
    Check 'the shared parent stays' (Test-Path -LiteralPath $base) $true
    Check 'the other VM''s disk stays' (Test-Path -LiteralPath $theirs) $true
    Check 'the ISO stays' (Test-Path -LiteralPath $iso) $true
    $deleted = @($r.data.deleted | ForEach-Object { [string]$_ })
    Check-True 'the result lists the own disk as deleted' ($deleted -contains $own)
    Check-True 'the result lists the checkpoint disk as deleted' ($deleted -contains $live)
    Check 'the parent is not listed as deleted' ($deleted -contains $base) $false
    Check 'the ISO is not listed as deleted' ($deleted -contains $iso) $false
    $keptBase = @($r.data.kept | Where-Object { [string]$_.path -eq $base })
    Check 'the parent is listed as kept, shared' @($keptBase | ForEach-Object { [string]$_.reason }) @('shared')
    Check 'the VM''s folder is removed' (Test-Path -LiteralPath $root) $false
    # the other VM's chain is untouched: its disk still reads through the parent
    Check 'the other VM''s disk still has its parent' ([string](Hyper-V\Get-VHD -Path $theirs).ParentPath) $base
    # the delete wrote its plan first and its end last: succeeded, its files named as outputs, and no hold left (ADR-0099 section 1b.5)
    $entry = Read-OpEntry $delOp
    try {
        Check 'the journal says succeeded' ([string]$entry.state) 'succeeded'
        Check 'it names three steps, all done' (@($entry.steps | Where-Object { $_.state -eq 'done' }).Count) 3
        Check-True 'the files it deleted are outputs that are gone' (@($entry.outputs | Where-Object { $_.state -eq 'gone' -and $_.value -eq $own }).Count -eq 1)
        Check 'no hold is left' (Test-OpSubKey ('Hold\' + $delOp)) $false
        Check 'the result carries the operation ID' ([string]$r.data.opId) $delOp
    } finally { Remove-OpSubKey ('Ops\' + $delOp) }
}
Case 'a delete with the files option and no list of VMs from the server refuses and changes nothing' 'real' {
    $vm = New-LcVm 'delnoids' (New-HvFolder 'lc-delnoids')
    Assert-LcRefused 'no _registeredVmIds' (Invoke-Lc 'vm_delete' $vm @{ deleteFiles = $true }) 'command_failed'
    Check 'the VM is still there' @(Hyper-V\Get-VM -Id $vm.Id -ErrorAction SilentlyContinue).Count 1
}
Case 'delete without the files option removes only the VM' 'real' {
    $dir = New-HvFolder 'lc-del2'
    $disk = Join-Path (New-HvFolder 'lc-disks') 'keep.vhdx'
    $null = Hyper-V\New-VHD -Path $disk -SizeBytes 64MB -Dynamic
    $vm = New-LcVm 'delkeep' $dir
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
    $r = Invoke-Lc 'vm_delete' $vm
    if ($r.ok -ne $true) { throw "delete refused: $($r.error.code): $($r.error.message)" }
    Check 'the VM is gone' @(Hyper-V\Get-VM -Id $vm.Id -ErrorAction SilentlyContinue).Count 0
    Check 'the disk stays' (Test-Path -LiteralPath $disk) $true
    Check 'nothing is listed as deleted' @($r.data.deleted).Count 0
}

# --- the old copy of a failed-over VM (ADR-0115 section 6.2, W3-7b): removed only when off or saved, never a replica, and its disks stay.
Case 'the old copy is removed only when off or saved, and never when it is a replica' 'hyperv' {
    $vm = New-LcVm 'oldrun' (New-HvFolder 'lc-oldrun')
    Hyper-V\Start-VM -VM $vm
    Assert-LcRefused 'a running copy' (Invoke-Lc 'vm_remove_old_copy' $vm) 'vm_running'
    Check 'the copy is still there and running' (Get-LcState $vm) 'running'
}
Case 'removing the old copy keeps its disks and lists them' 'real' {
    $disk = Join-Path (New-HvFolder 'lc-olddisk') 'old.vhdx'
    $null = Hyper-V\New-VHD -Path $disk -SizeBytes 64MB -Dynamic
    $vm = New-LcVm 'oldcopy' (New-HvFolder 'lc-oldcopy')
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
    $op = [guid]::NewGuid().ToString()
    try {
        $r = Invoke-Lc 'vm_remove_old_copy' $vm @{ opId = $op }
        if ($r.ok -ne $true) { throw "removal refused: $($r.error.code): $($r.error.message)" }
        Check 'the copy is gone' @(Hyper-V\Get-VM -Id $vm.Id -ErrorAction SilentlyContinue).Count 0
        Check 'its disk stays' (Test-Path -LiteralPath $disk) $true
        Check 'and is listed as kept' @($r.data.kept | ForEach-Object { ([string]$_).ToLowerInvariant() }) @($disk.ToLowerInvariant())
        Check 'it had no replication to remove' $r.data.replicationRemoved $false
        Check 'the result carries the operation ID' ([string]$r.data.opId) $op
    } finally { Remove-OpSubKey ('Ops\' + $op) }
}
Case 'removing the old primary copy removes its replication with the piped object, then the copy; a replica is refused' 'standin' {
    $vm = New-LcVm 'oldprim' (New-HvFolder 'lc-oldprim')
    Reset-StandInReplication
    Set-StandInReplication $vm 'Error' 'Primary' 'Critical'
    $op = [guid]::NewGuid().ToString()
    try {
        $r = Invoke-Lc 'vm_remove_old_copy' $vm @{ opId = $op }
        if ($r.ok -ne $true) { throw "removal refused: $($r.error.code): $($r.error.message)" }
        Check 'the replication was removed once, by the piped object' @(Get-StandInReplicationCalls) @('Remove-VMReplication')
        Check 'it says so' $r.data.replicationRemoved $true
        Check 'the copy is gone' @(Hyper-V\Get-VM -Id $vm.Id -ErrorAction SilentlyContinue).Count 0
    } finally { Remove-OpSubKey ('Ops\' + $op) }
    $rep = New-LcVm 'oldrepl' (New-HvFolder 'lc-oldrepl')
    Reset-StandInReplication
    Set-StandInReplication $rep 'Replicating' 'Replica'
    Assert-LcRefused 'a replica' (Invoke-Lc 'vm_remove_old_copy' $rep) 'replica_state'
    Check 'nothing was called' @(Get-StandInReplicationCalls).Count 0
    Check 'the replica is still there' @(Hyper-V\Get-VM -Id $rep.Id -ErrorAction SilentlyContinue).Count 1
}
