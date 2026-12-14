# Cases for WP-H (ADR-0099 sections 4 and 9; server/internal/winmod/hyperv/host/src and its generated scripts): host_set, service_restart
# and health. Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# host_set runs on both backends (the stand-ins model Get-VMHost and Set-VMHost); the real runs put the host's own settings back.
# service_restart's refusals run on both (they happen before the service is touched); the restart itself is real only, with a running
# VM beside it. health reads real VMs and checkpoints on the real backend; the stand-ins make the states a runner cannot (a critical
# VM, a lost heartbeat, a replica checkpoint, an unknown heartbeat value).

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'host'

# Get-VMHost keeps the host object it read for about two seconds in each process, so a read here right after host_set (which runs in
# its own process) can still show the old value. The real backend therefore reads the service's own settings, which are never stale.
function Get-HsHost {
    if ($script:HvBackend -ne 'real') { return (Hyper-V\Get-VMHost) }
    $w = Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_VirtualSystemManagementServiceSettingData
    return [pscustomobject]@{ VirtualMachinePath = $w.DefaultExternalDataRoot; VirtualHardDiskPath = $w.DefaultVirtualHardDiskPath; NumaSpanningEnabled = $w.NumaSpanningEnabled; EnableEnhancedSessionMode = $w.EnhancedSessionModeEnabled }
}
function Invoke-Hs([string]$Action, [hashtable]$Params) {
    $q = @{ device = 'TEST-HOST' }
    foreach ($k in $Params.Keys) { $q[$k] = $Params[$k] }
    return (Invoke-HvScript 'host' $Action $q)
}
function Restore-HsHost($Saved) {
    Hyper-V\Set-VMHost -VirtualMachinePath $Saved.VirtualMachinePath -VirtualHardDiskPath $Saved.VirtualHardDiskPath -EnableEnhancedSessionMode ([bool]$Saved.EnableEnhancedSessionMode)
    # NUMA spanning is written only when it differs: Hyper-V refuses to write it while a virtual machine runs, even the same value
    if (((Get-HsHost).NumaSpanningEnabled -eq $true) -ne [bool]$Saved.NumaSpanningEnabled) { Hyper-V\Set-VMHost -NumaSpanningEnabled ([bool]$Saved.NumaSpanningEnabled) }
}
# Whether a virtual machine that is not ours runs here (a host with its own machines): NUMA spanning is not flipped on such a host.
function Test-HsForeignVmRunning {
    return (@(Hyper-V\Get-VM -ErrorAction SilentlyContinue | Where-Object { -not ([string]$_.Name).StartsWith('hvci-', [StringComparison]::Ordinal) -and @('off', 'saved') -notcontains (ConvertTo-EnumText $_.State) }).Count -gt 0)
}
function Save-HsHost {
    $h = Get-HsHost
    return [pscustomobject]@{ VirtualMachinePath = [string]$h.VirtualMachinePath; VirtualHardDiskPath = [string]$h.VirtualHardDiskPath; NumaSpanningEnabled = ($h.NumaSpanningEnabled -eq $true); EnableEnhancedSessionMode = ($h.EnableEnhancedSessionMode -eq $true) }
}

# --- host_set
Case 'host_set refuses a request with no computer, with nothing to change, and a bad path, and a bad path changes nothing' 'hyperv' {
    $saved = Save-HsHost
    try {
        $good = New-HvFolder 'hs-good'
        Check 'no computer' (Get-HvCode (Invoke-HvScript 'host' 'host_set' @{ numaSpanning = $true })) 'invalid_params'
        Check 'nothing to change' (Get-HvCode (Invoke-Hs 'host_set' @{})) 'invalid_params'
        Check 'a folder that is not there' (Get-HvCode (Invoke-Hs 'host_set' @{ vmPath = (Join-Path $good 'nope') })) 'path_refused'
        Check 'a path with a letter that is no drive' (Get-HvCode (Invoke-Hs 'host_set' @{ vmPath = 'Q:\no\such\drive' })) 'path_refused'
        Check 'a short name' (Get-HvCode (Invoke-Hs 'host_set' @{ vhdPath = ($good + '\PROGRA~1') })) 'path_refused'
        # the first path is good, the second is not: every path is checked before the first change
        $r = Invoke-Hs 'host_set' @{ vmPath = $good; vhdPath = (Join-Path $good 'nope'); numaSpanning = (-not $saved.NumaSpanningEnabled) }
        Check 'a bad second path' (Get-HvCode $r) 'path_refused'
        $now = Save-HsHost
        Check 'the VM path is unchanged' $now.VirtualMachinePath $saved.VirtualMachinePath
        Check 'NUMA spanning is unchanged' $now.NumaSpanningEnabled $saved.NumaSpanningEnabled
    } finally { Restore-HsHost $saved }
}
Case 'host_set changes the two folders, reads them back, and says old and new as text' 'hyperv' {
    $saved = Save-HsHost
    try {
        $vmDir = New-HvFolder 'hs-vm'
        $vhdDir = New-HvFolder 'hs-vhd'
        $r = Invoke-Hs 'host_set' @{ vmPath = $vmDir; vhdPath = $vhdDir }
        if ($r.ok -ne $true) { throw "host_set refused: $($r.error.code): $($r.error.message)" }
        Check 'done' $r.data.done $true
        Check 'no restart for folders' $r.data.restartNeeded $false
        $now = Save-HsHost
        Check 'VM path read back' $now.VirtualMachinePath $vmDir
        Check 'VHD path read back' $now.VirtualHardDiskPath $vhdDir
        Check-True 'old is text' ($r.data.old -is [string])
        Check 'old names the earlier VM folder' (ConvertFrom-Json $r.data.old).vmPath $saved.VirtualMachinePath
        Check 'new names the new VM folder' (ConvertFrom-Json $r.data.new).vmPath $vmDir
    } finally { Restore-HsHost $saved }
}
Case 'host_set: NUMA spanning needs a restart only when it changes, and enhanced session is left alone' 'hyperv' {
    if (Test-HsForeignVmRunning) { Write-Host '    (skipped: a virtual machine of this host runs, and NUMA spanning cannot be changed while one does)'; return }
    $saved = Save-HsHost
    try {
        $flip = (-not $saved.NumaSpanningEnabled)
        $r = Invoke-Hs 'host_set' @{ numaSpanning = $flip }
        if ($r.ok -ne $true) { throw "host_set refused: $($r.error.code): $($r.error.message)" }
        Check 'a change needs a restart' $r.data.restartNeeded $true
        Check 'NUMA spanning read back' (Save-HsHost).NumaSpanningEnabled $flip
        $same = Invoke-Hs 'host_set' @{ numaSpanning = $flip }
        Check 'the same value needs none' $same.data.restartNeeded $false
        Check 'enhanced session is not a host_set setting' (Get-HvCode (Invoke-Hs 'host_set' @{ enhancedSession = $true })) 'invalid_params'
        Check 'enhanced session was left alone' (Save-HsHost).EnableEnhancedSessionMode $saved.EnableEnhancedSessionMode
        Check 'the other settings were left alone' (Save-HsHost).VirtualMachinePath $saved.VirtualMachinePath
    } finally { Restore-HsHost $saved }
}

# --- host_set is all or nothing: every precondition is checked before the first change, and a later failure puts the earlier changes back
Case 'host_set refuses a NUMA change while a virtual machine runs, before it changes the two folders' 'hyperv' {
    $saved = Save-HsHost
    $dir = New-HvFolder 'hs-run'
    $vm = Hyper-V\New-VM -Name (New-HvName 'hsrun') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    try {
        Hyper-V\Start-VM -VM $vm -ErrorAction SilentlyContinue
        # Hyper-V reports a machine that is on its way up as starting, and one that cannot start goes back to off: wait for it to settle.
        $until = [datetime]::UtcNow.AddSeconds(20)
        while ([datetime]::UtcNow -lt $until -and (ConvertTo-EnumText (Hyper-V\Get-VM -Id $vm.Id).State) -eq 'starting') { Start-Sleep -Milliseconds 500 }
        # a host that cannot start a machine of ours but has one of its own running shows the same refusal; one with none cannot show it
        if ((ConvertTo-EnumText (Hyper-V\Get-VM -Id $vm.Id).State) -ne 'running' -and -not (Test-HsForeignVmRunning)) { Write-Host '    (skipped: no virtual machine of this host runs, and this host could not start one)'; return }
        $vmDir = New-HvFolder 'hs-nvm'
        $vhdDir = New-HvFolder 'hs-nvhd'
        $r = Invoke-Hs 'host_set' @{ vmPath = $vmDir; vhdPath = $vhdDir; numaSpanning = (-not $saved.NumaSpanningEnabled) }
        Check 'refused, with the reason' (Get-HvCode $r) 'vm_must_be_off'
        $msg = [string]$r.error.message
        Check-True 'the reason says nothing was changed' ($msg.Contains('Nothing was changed'))
        $now = Save-HsHost
        Check 'the VM folder is as it was' $now.VirtualMachinePath $saved.VirtualMachinePath
        Check 'the VHD folder is as it was' $now.VirtualHardDiskPath $saved.VirtualHardDiskPath
        Check 'NUMA spanning is as it was' $now.NumaSpanningEnabled $saved.NumaSpanningEnabled
        # the same request with the value NUMA spanning already has is not refused for a running VM
        $ok = Invoke-Hs 'host_set' @{ vmPath = $vmDir; numaSpanning = $saved.NumaSpanningEnabled }
        if ($ok.ok -ne $true) { throw "host_set refused: $($ok.error.code): $($ok.error.message)" }
        Check 'a folder alone is changed while it runs' (Save-HsHost).VirtualMachinePath $vmDir
    } finally {
        Hyper-V\Stop-VM -VM $vm -TurnOff -Force -ErrorAction SilentlyContinue
        Hyper-V\Remove-VM -VM $vm -Force -ErrorAction SilentlyContinue
        Restore-HsHost $saved
    }
}
Case 'host_set puts the folders back when a later change fails' 'standin' {
    $saved = Save-HsHost
    $mod = Get-Module -Name 'Hyper-V' | Select-Object -First 1
    try {
        $vmDir = New-HvFolder 'hs-bvm'
        $vhdDir = New-HvFolder 'hs-bvhd'
        & $mod { $script:HostFailNuma = $true }
        $r = Invoke-Hs 'host_set' @{ vmPath = $vmDir; vhdPath = $vhdDir; numaSpanning = (-not $saved.NumaSpanningEnabled) }
        & $mod { $script:HostFailNuma = $false }
        Check-True 'the request failed' ($r.ok -ne $true)
        $now = Save-HsHost
        Check 'the VM folder was put back' $now.VirtualMachinePath $saved.VirtualMachinePath
        Check 'the VHD folder was put back' $now.VirtualHardDiskPath $saved.VirtualHardDiskPath
        Check 'NUMA spanning is as it was' $now.NumaSpanningEnabled $saved.NumaSpanningEnabled
    } finally {
        & $mod { $script:HostFailNuma = $false }
        Restore-HsHost $saved
    }
}

# --- service_restart: what stops it
Case 'what blocks a restart: a running job, an open operation, a live hold, and nothing' 'pure' {
    $keep = @{}
    foreach ($n in 'Get-JobRows', 'Get-OpSubKeyNames', 'Test-HostHold', 'Read-OpEntry') { $keep[$n] = (Get-Item -Path "Function:\$n").ScriptBlock }
    $global:HsJobs = @()
    $global:HsEntries = @()
    $global:HsEntryState = @{}
    function global:Read-OpEntry([string]$OpId) { if ($global:HsEntryState.ContainsKey($OpId)) { return [pscustomobject]@{ state = $global:HsEntryState[$OpId] } } return $null }
    $global:HsHold = $false
    function global:Get-JobRows { return @($global:HsJobs) }
    function global:Get-OpSubKeyNames([string]$Sub) { if ($Sub -eq 'Ops') { return @($global:HsEntries) } return @() }
    function global:Test-HostHold { return $global:HsHold }
    try {
        Check 'nothing open' (Get-RestartBlocker) ''
        foreach ($s in 'new', 'starting', 'running', 'suspended', 'shutting_down') {
            $global:HsJobs = @([pscustomobject]@{ state = $s })
            Check-True "a $s job blocks" ((Get-RestartBlocker) -ne '')
        }
        foreach ($s in 'completed', 'terminated', 'killed', 'exception', 'service', 'unknown') {
            $global:HsJobs = @([pscustomobject]@{ state = $s })
            Check "a $s job does not" (Get-RestartBlocker) ''
        }
        $global:HsJobs = @()
        $global:HsEntries = @('aabbccdd-0000-0000-0000-000000000001')
        Check-True 'an unreadable journal entry blocks' ((Get-RestartBlocker) -like '*operation*')
        foreach ($s in 'starting', 'running', 'interrupted') {
            $global:HsEntryState = @{ 'aabbccdd-0000-0000-0000-000000000001' = $s }
            Check-True "a $s journal entry blocks" ((Get-RestartBlocker) -like '*operation*')
        }
        # an entry that has ended stays in the journal for 30 days and holds nothing
        foreach ($s in 'succeeded', 'failed', 'canceled', 'rolled_back', 'abandoned') {
            $global:HsEntryState = @{ 'aabbccdd-0000-0000-0000-000000000001' = $s }
            Check "a $s journal entry does not block" (Get-RestartBlocker) ''
        }
        $global:HsEntryState = @{}
        $global:HsEntries = @()
        $global:HsHold = $true
        Check-True 'a live hold blocks' ((Get-RestartBlocker) -like '*holding*')
    } finally {
        foreach ($n in $keep.Keys) { Set-Item -Path "Function:\global:$n" -Value $keep[$n] }
    }
}
Case 'service_restart refuses while an operation is open, and with no computer named' 'hyperv' {
    Initialize-OpRegistry
    $id = [guid]::NewGuid().ToString()
    try {
        New-OpSubKey ('Ops\' + $id)
        $r = Invoke-Hs 'service_restart' @{}
        Check 'jobs_running' (Get-HvCode $r) 'jobs_running'
        Check-True 'it says what to do' ($r.error.message -like '*Wait*')
    } finally { Remove-OpSubKey ('Ops\' + $id) }
    Check 'no computer' (Get-HvCode (Invoke-HvScript 'host' 'service_restart' @{})) 'invalid_params'
}
Case 'service_restart restarts the service, and a running VM keeps running' 'real' {
    if (Test-HsForeignVmRunning) { Write-Host '    (skipped: a virtual machine of this host runs, and the Virtual Machine Management service is not restarted under it)'; return }
    $vm = Hyper-V\New-VM -Name (New-HvName 'hs-restart') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'hs-restart')
    Hyper-V\Start-VM -VM $vm -ErrorAction SilentlyContinue
    if ((ConvertTo-EnumText (Hyper-V\Get-VM -Id $vm.Id).State) -ne 'running') { Write-Host '    (skipped: this host could not start a virtual machine to keep running, and the service is not restarted without one)'; return }
    $before = (Get-Service -Name vmms).Status.ToString()
    $r = Invoke-Hs 'service_restart' @{}
    if ($r.ok -ne $true) { throw "service_restart refused: $($r.error.code): $($r.error.message)" }
    Check 'done' $r.data.done $true
    Check 'it was running before' (ConvertFrom-Json $r.data.old).service 'running'
    Check 'and after' (ConvertFrom-Json $r.data.new).service 'running'
    Check 'the service runs' (Get-Service -Name vmms).Status.ToString() 'Running'
    # the provider answers again a moment after the service reports Running
    $until = [datetime]::UtcNow.AddSeconds(60)
    $again = $null
    while ($null -eq $again -and [datetime]::UtcNow -lt $until) {
        try { $again = Hyper-V\Get-VM -Id $vm.Id -ErrorAction Stop } catch { Start-Sleep -Seconds 2 }
    }
    if ($null -eq $again) { throw 'Hyper-V did not answer within a minute of the restart' }
    Check 'the VM keeps running' (ConvertTo-EnumText $again.State) 'running'
    Check 'the service was running when the case began' $before 'Running'
}

# --- health
Case 'health: an empty host answers with no problems' 'hyperv' {
    $r = Invoke-HvScript 'host' 'health' @{}
    if ($r.ok -ne $true) { throw "health refused: $($r.error.code): $($r.error.message)" }
    Check 'critical' $r.data.critical.count 0
    Check 'heartbeat' $r.data.heartbeatLost.count 0
    Check 'checkpoints are a list' @($r.data.checkpoints.items).Count $r.data.checkpoints.total
}
Case 'health reads real VMs: states as enums, the oldest checkpoint, and nothing else of the VM' 'real' {
    $dir = New-HvFolder 'hs-health'
    $vm = Hyper-V\New-VM -Name (New-HvName 'hs-health') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'first'
    Start-Sleep -Seconds 2
    Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'second'
    $r = Invoke-HvScript 'host' 'health' @{}
    if ($r.ok -ne $true) { throw "health refused: $($r.error.code): $($r.error.message)" }
    Check 'the service runs' $r.data.serviceState 'running'
    $mine = @($r.data.checkpoints.items | Where-Object { $_.vmId -eq (ConvertTo-GuidText $vm.Id) })
    Check 'one entry for the VM: its oldest checkpoint of the type' $mine.Count 1
    Check-True 'the type is an enum' ($mine[0].type -cmatch '^[a-z_]+$')
    Check-True 'its age is not negative' ($mine[0].ageSeconds -ge 0)
    Check 'an off VM with no autostart is no offender' @($r.data.autoStartOff.vms | Where-Object { $_.id -eq (ConvertTo-GuidText $vm.Id) }).Count 0
    Check 'an off VM has no heartbeat to lose' @($r.data.heartbeatLost.vms | Where-Object { $_.id -eq (ConvertTo-GuidText $vm.Id) }).Count 0
}
Case 'health on the stand-ins: critical, lost heartbeat (and not the other heartbeat values), replication, autostart and replica checkpoints' 'standin' {
    $mk = {
        param([string]$Label)
        $v = Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'hs-h')
        Add-Member -InputObject $v -NotePropertyName AutomaticStartAction -NotePropertyValue ([Microsoft.HyperV.PowerShell.StartAction]::Nothing) -Force
        return $v
    }
    $crit = & $mk 'crit'; $crit.State = [Microsoft.HyperV.PowerShell.VMState]::RunningCritical
    $lost = & $mk 'lost'; Hyper-V\Start-VM -VM $lost; $lost.Heartbeat = [Microsoft.HyperV.PowerShell.VMHeartbeatStatus]::LostCommunication
    $nocontact = & $mk 'nocontact'; Hyper-V\Start-VM -VM $nocontact
    $okish = & $mk 'ok'; Hyper-V\Start-VM -VM $okish; $okish.Heartbeat = [Microsoft.HyperV.PowerShell.VMHeartbeatStatus]::OkApplicationsUnknown
    $pausedLost = & $mk 'pausedlost'; Hyper-V\Start-VM -VM $pausedLost; $pausedLost.Heartbeat = [Microsoft.HyperV.PowerShell.VMHeartbeatStatus]::LostCommunication; $pausedLost.State = [Microsoft.HyperV.PowerShell.VMState]::Paused
    $repl = & $mk 'repl'; $repl.ReplicationHealth = [Microsoft.HyperV.PowerShell.VMReplicationHealthState]::Critical
    $auto = & $mk 'auto'; $auto.AutomaticStartAction = [Microsoft.HyperV.PowerShell.StartAction]::Start
    $autoIfRunning = & $mk 'autoir'; $autoIfRunning.AutomaticStartAction = [Microsoft.HyperV.PowerShell.StartAction]::StartIfRunning
    $ck = & $mk 'ck'
    Hyper-V\Checkpoint-VM -VM $ck -SnapshotName 'standard-new'
    Hyper-V\Checkpoint-VM -VM $ck -SnapshotName 'standard-old'
    Hyper-V\Checkpoint-VM -VM $ck -SnapshotName 'replica-older'
    $snaps = @(Hyper-V\Get-VMSnapshot -VM $ck)
    $names = @{ 'standard-new' = 2; 'standard-old' = 10; 'replica-older' = 30 }
    foreach ($s in $snaps) {
        $s.CreationTime = [datetime]::UtcNow.AddDays(-$names[$s.Name])
        $type = [Microsoft.HyperV.PowerShell.SnapshotType]::Standard
        if ($s.Name -eq 'replica-older') { $type = [Microsoft.HyperV.PowerShell.SnapshotType]::Replica }
        Add-Member -InputObject $s -NotePropertyName SnapshotType -NotePropertyValue $type -Force
    }
    $r = Invoke-HvScript 'host' 'health' @{}
    if ($r.ok -ne $true) { throw "health refused: $($r.error.code): $($r.error.message)" }
    $ids = { param($g) @($g.vms | ForEach-Object { $_.id }) }
    Check 'critical' (& $ids $r.data.critical) @(ConvertTo-GuidText $crit.Id)
    Check 'critical state is an enum' $r.data.critical.vms[0].state 'running_critical'
    Check 'only a running VM with LostCommunication' (& $ids $r.data.heartbeatLost) @(ConvertTo-GuidText $lost.Id)
    Check 'replication applies' $r.data.replicationApplies $true
    Check 'replication critical' (& $ids $r.data.replicationCritical) @(ConvertTo-GuidText $repl.Id)
    Check 'only Start is an autostart that is off' (& $ids $r.data.autoStartOff) @(ConvertTo-GuidText $auto.Id)
    $mine = @($r.data.checkpoints.items | Where-Object { $_.vmId -eq (ConvertTo-GuidText $ck.Id) })
    Check 'one standard checkpoint of the VM, the oldest, no replica one' @($mine | ForEach-Object { $_.type }) @('standard')
    Check 'it is the ten-day one' ([int]($mine[0].ageSeconds / 86400)) 10
    Check 'the VM count' $r.data.vmCount 9
}
Case 'health without replication says replication does not apply' 'standin' {
    Reset-StandIn  # the model keeps the earlier case's VMs, and one of them replicates
    $null = Hyper-V\New-VM -Name (New-HvName 'hs-norepl') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'hs-n')
    $r = Invoke-HvScript 'host' 'health' @{}
    Check 'it does not apply' $r.data.replicationApplies $false
}
Case 'the offender list keeps 20 of any count, and the count stays whole' 'pure' {
    $rows = 1..45 | ForEach-Object { [ordered]@{ id = [string]$_; name = "vm$_"; state = 'running_critical' } }
    $g = New-OffenderGroup $rows
    Check 'count' $g.count 45
    Check 'listed' @($g.vms).Count 20
    $none = New-OffenderGroup @()
    Check 'none' @($none.count, @($none.vms).Count) @(0, 0)
}
