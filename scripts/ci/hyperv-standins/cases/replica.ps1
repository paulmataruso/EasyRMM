# Cases for the Hyper-V Replica scripts (ADR-0117, WP-R): the generated files in server/internal/winmod/hyperv/replica/scripts, run with their
# parameters on standard input through Invoke-HvScript (harness.ps1), and the steps of the runner's operations, run as functions.
# Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# Replication needs a second computer, so the real backend cannot show it: every case that reads or changes a replication runs on the
# stand-ins (standins.d/replica.ps1), which move a virtual machine's replication state the way Hyper-V does and write down every call that
# changes something. What the cases check is what must hold wherever the scripts run: only the transitions of the table are made, the VM is
# found by its ID, a refusal changes nothing, replica_remove calls Remove-VMReplication and nothing else, and no step deletes or turns off.
# The runner itself (a boot is an interruption, nothing is started after one) is proven by scripts/ci/test-hyperv-runner.ps1; the whole of
# Replica on two real hosts is proven in the proof pass.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'replica'
$script:RpRepo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$null = Import-HvFunctions (Join-Path $script:RpRepo 'server/internal/winmod/hyperv/replica/src/steps.psm1')

function Invoke-Rp([string]$Action, $Params = @{}) { return (Invoke-HvScript 'replica' $Action $Params) }
function New-RpVm([string]$State, [string]$Mode, [string]$Health = 'Normal', [string]$Label = 'rp') {
    Reset-StandInReplication
    $vm = Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder "rp-$Label")
    Set-StandInReplication $vm $State $Mode $Health
    return $vm
}
function Get-RpVmParams($Vm, $Extra = @{}) {
    $q = @{ vmId = ([string]$Vm.Id).ToLowerInvariant(); vmName = [string]$Vm.Name }
    foreach ($k in $Extra.Keys) { $q[$k] = $Extra[$k] }
    return $q
}
function Get-RpNow($Vm) { return (Get-RpSnapshot ([string]$Vm.Id).ToLowerInvariant()) }
function Get-RpCalls { return @(Get-StandInReplicationCalls) }
function New-RpEntry($Vm, $Params) {
    $p = [ordered]@{ vmId = ([string]$Vm.Id).ToLowerInvariant() }
    foreach ($k in $Params.Keys) { $p[$k] = $Params[$k] }
    return [pscustomobject]@{ opId = [guid]::NewGuid().ToString(); kind = 'replica_x'; params = [pscustomobject]$p; outputs = @(); steps = @() }
}

# --- the table
Case 'the table allows a transition only where it is listed' 'pure' {
    $snap = { param($m, $s) [pscustomobject]@{ mode = $m; state = $s } }
    Check 'enable on a VM with no replication' (Test-RpAllowed 'enable' (& $snap 'none' 'disabled')) $true
    Check 'enable on a primary' (Test-RpAllowed 'enable' (& $snap 'primary' 'replicating')) $false
    Check 'prepare on a replicating primary' (Test-RpAllowed 'failover_prepare' (& $snap 'primary' 'replicating')) $true
    Check 'prepare on a replica' (Test-RpAllowed 'failover_prepare' (& $snap 'replica' 'replicating')) $false
    Check 'prepare on one in error' (Test-RpAllowed 'failover_prepare' (& $snap 'primary' 'error')) $false
    Check 'cancel a prepared failover' (Test-RpAllowed 'failover_cancel' (& $snap 'primary' 'prepared_for_failover')) $true
    Check 'cancel when nothing is prepared' (Test-RpAllowed 'failover_cancel' (& $snap 'primary' 'replicating')) $false
    Check 'reverse after a failover' (Test-RpAllowed 'reverse' (& $snap 'replica' 'failed_over_waiting_completion')) $true
    Check 'reverse before a failover' (Test-RpAllowed 'reverse' (& $snap 'replica' 'replicating')) $false
    Check 'remove from a test replica' (Test-RpAllowed 'remove' (& $snap 'test_replica' 'replicating')) $false
    Check 'remove while prepared' (Test-RpAllowed 'remove' (& $snap 'primary' 'prepared_for_failover')) $false
    Check 'what a replicating primary may do' (@(Get-RpAllowedList (& $snap 'primary' 'replicating'))) @('failover_prepare', 'remove', 'suspend')
    Check 'nothing for an action that is not in it' (Test-RpAllowed 'delete' (& $snap 'primary' 'replicating')) $false
    Check 'the refusal is replica_state' (Get-Stop { Assert-RpAllowed 'enable' (& $snap 'replica' 'failed_over') }).code 'replica_state'
}

# --- replica_status
Case 'replica_status reads a VM by its ID: its real state, what may start now and what shields it' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    $r = Invoke-Rp 'replica_status' @{ vmId = ([string]$vm.Id).ToLowerInvariant() }
    Check-True 'answers' ($r.ok -eq $true)
    Check 'scope' $r.data.scope 'vm'
    Check 'state' $r.data.vm.state 'replicating'
    Check 'mode' $r.data.vm.mode 'primary'
    Check 'allowed' @($r.data.vm.allowed) @('failover_prepare', 'remove', 'suspend')
    Check 'the VM is registered, so its configuration is protected' $r.data.vm.protection.protected $true
    Check 'kerberos over HTTP is said to be unencrypted' $r.data.vm.unencrypted $true
    Check 'a VM that is not there' (Get-HvCode (Invoke-Rp 'replica_status' @{ vmId = [guid]::NewGuid().ToString() })) 'not_found'
    Check 'nothing was changed' @(Get-RpCalls).Count 0
}
Case 'replica_status of a VM with no replication offers only turning it on' 'standin' {
    $vm = New-RpVm 'Disabled' 'None' 'NotApplicable'
    $r = Invoke-Rp 'replica_status' (Get-RpVmParams $vm)
    Check 'allowed' @($r.data.vm.allowed) @('enable')
    Check 'not unencrypted' $r.data.vm.unencrypted $false
}
Case 'replica_status of the host says how it accepts replicas, whom, and whether the firewall lets the listener in' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -KerberosAuthenticationPort 80
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'hv1.corp.example' -ReplicaStorageLocation 'D:\Replicas' -TrustGroup 'EasyRMM'
    Reset-StandInReplicationCalls
    $r = Invoke-Rp 'replica_status' @{}
    Check 'scope' $r.data.scope 'host'
    Check 'enabled' $r.data.host.enabled $true
    Check 'authentication' $r.data.host.authentication 'kerberos'
    Check 'port' $r.data.host.kerberosPort 80
    Check 'the firewall rule is there and off' @($r.data.host.firewall.present, $r.data.host.firewall.enabled) @($true, $false)
    Check 'one authorization' @($r.data.host.authorizations).Count 1
    Check 'the primary' $r.data.host.authorizations[0].primary 'hv1.corp.example'
    Check 'the replica VM is listed' @($r.data.host.vms | Where-Object { $_.mode -eq 'replica' }).Count 1
    Set-StandInFirewallRule $false $false
    Check 'no rule' (Invoke-Rp 'replica_status' @{}).data.host.firewall.present $false
}

# --- replica_remove: Remove-VMReplication only
Case 'replica_remove calls Remove-VMReplication once and nothing else, and the VM and its files stay' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $r = Invoke-Rp 'replica_remove' (Get-RpVmParams $vm)
    Check-True 'done' ($r.ok -eq $true -and $r.data.done -eq $true)
    Check 'the only call' @(Get-RpCalls) @('Remove-VMReplication')
    Check 'the replication is off' @($r.data.state, $r.data.mode) @('disabled', 'none')
    Check 'the VM is still registered' @(Hyper-V\Get-VM -Id $vm.Id).Count 1
    Check 'and its configuration is protected' $r.data.protection.protected $true
    Check 'its old state is in the audit text' ($r.data.old -like '*replicating*') $true
}
Case 'the stand-in models the real host: Remove-VMReplication -VM <object>, -VMName and a piped VM fail, the piped replication object works' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    $bad = { param($f) try { & $f; 'no error' } catch { [string]$_.Exception.Message } }
    Check-True '-VM <object> fails' ((& $bad { Hyper-V\Remove-VMReplication -VM $vm -Confirm:$false -ErrorAction Stop }) -like '*Object reference not set*')
    Check-True 'a VM piped from Get-VM -Id fails' ((& $bad { Hyper-V\Get-VM -Id $vm.Id | Hyper-V\Remove-VMReplication -Confirm:$false -ErrorAction Stop }) -like '*Object reference not set*')
    Check 'nothing changed' (Get-RpNow $vm).state 'replicating'
    Hyper-V\Get-VMReplication -VM $vm | Hyper-V\Remove-VMReplication -Confirm:$false -ErrorAction Stop
    Check 'the piped replication object works' (Get-RpNow $vm).state 'disabled'
}
Case 'replica_remove refuses every state the table does not list, and changes nothing' 'standin' {
    foreach ($x in @(@('Disabled', 'None'), @('PreparedForFailover', 'Primary'), @('FailedOverWaitingCompletion', 'Replica'), @('Resynchronizing', 'Primary'),
            @('RecoveryInProgress', 'Replica'), @('Replicating', 'TestReplica'), @('Replicating', 'ExtendedReplica'))) {
        $vm = New-RpVm $x[0] $x[1]
        Check ('refused in ' + $x[1] + '/' + $x[0]) (Get-HvCode (Invoke-Rp 'replica_remove' (Get-RpVmParams $vm))) 'replica_state'
        Check ('no call in ' + $x[1] + '/' + $x[0]) @(Get-RpCalls).Count 0
    }
}
Case 'replica_remove finds the VM by ID: a renamed VM, an unknown ID and a clustered VM are refused before anything is called' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'renamed' (Get-HvCode (Invoke-Rp 'replica_remove' @{ vmId = ([string]$vm.Id).ToLowerInvariant(); vmName = 'an other name' })) 'vm_renamed'
    Check 'unknown' (Get-HvCode (Invoke-Rp 'replica_remove' @{ vmId = [guid]::NewGuid().ToString(); vmName = 'x' })) 'not_found'
    $vm.IsClustered = $true
    Check 'clustered' (Get-HvCode (Invoke-Rp 'replica_remove' (Get-RpVmParams $vm))) 'clustered_vm'
    Check 'no call' @(Get-RpCalls).Count 0
}
Case 'replica_remove with Hyper-V refusing leaves the state as it was and says so' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    Set-StandInReplicationFailure 'Remove-VMReplication' 'The operation failed.'
    Check 'the code' (Get-HvCode (Invoke-Rp 'replica_remove' (Get-RpVmParams $vm))) 'command_failed'
    Check 'still replicating' (Get-RpNow $vm).state 'replicating'
}

# --- replica_suspend, replica_resume, replica_resync
Case 'suspend, resume (also from an error) and resynchronize make only their own transition, with the piped replication object' 'standin' {
    foreach ($x in @(
            @('replica_suspend', 'Replicating', 'Suspend-VMReplication', 'suspended'),
            @('replica_resume', 'Suspended', 'Resume-VMReplication', 'replicating'),
            @('replica_resume', 'Error', 'Resume-VMReplication', 'replicating'),
            @('replica_resync', 'ResynchronizeSuspended', 'Resume-VMReplication(-Resynchronize)', 'resynchronizing'))) {
        $vm = New-RpVm $x[1] 'Primary'
        $r = Invoke-Rp $x[0] (Get-RpVmParams $vm)
        Check-True ($x[0] + ' from ' + $x[1] + ' is done') ($r.ok -eq $true -and $r.data.done -eq $true)
        Check ($x[0] + ' from ' + $x[1] + ' called') @(Get-RpCalls) @($x[2])
        Check ($x[0] + ' from ' + $x[1] + ' left') $r.data.state $x[3]
    }
}
Case 'suspend, resume and resynchronize refuse every other state, a replica, and a clustered VM, and call nothing' 'standin' {
    foreach ($x in @(
            @('replica_suspend', 'Suspended', 'Primary'), @('replica_suspend', 'Replicating', 'Replica'), @('replica_suspend', 'PreparedForFailover', 'Primary'),
            @('replica_resume', 'Replicating', 'Primary'), @('replica_resume', 'Suspended', 'Replica'), @('replica_resume', 'ResynchronizeSuspended', 'Primary'),
            @('replica_resync', 'Error', 'Primary'), @('replica_resync', 'Resynchronizing', 'Primary'), @('replica_resync', 'ResynchronizeSuspended', 'Replica'),
            @('replica_resync', 'Disabled', 'None'))) {
        $vm = New-RpVm $x[1] $x[2]
        Check ($x[0] + ' refused in ' + $x[2] + '/' + $x[1]) (Get-HvCode (Invoke-Rp $x[0] (Get-RpVmParams $vm))) 'replica_state'
        Check ($x[0] + ' no call in ' + $x[2] + '/' + $x[1]) @(Get-RpCalls).Count 0
    }
    $vm = New-RpVm 'Replicating' 'Primary'
    $vm.IsClustered = $true
    Check 'clustered' (Get-HvCode (Invoke-Rp 'replica_suspend' (Get-RpVmParams $vm))) 'clustered_vm'
    Check 'no call' @(Get-RpCalls).Count 0
}
Case 'the placeholder of a rolled-back replica_enable can be removed' 'standin' {
    $vm = New-RpVm 'WaitingForInitialReplication' 'Replica'
    Check-True 'done' ((Invoke-Rp 'replica_remove' (Get-RpVmParams $vm)).ok -eq $true)
    Check 'the only call' @(Get-RpCalls) @('Remove-VMReplication')
}
Case 'replica_recovery_points lists a replica''s checkpoints of the Replica types, newest first, and none of a primary' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    foreach ($n in @('standard', 'older', 'newer')) {
        Hyper-V\Checkpoint-VM -VM $vm -SnapshotName $n
    }
    foreach ($s in @(Hyper-V\Get-VMSnapshot -VM $vm)) {
        $type = 'Standard'
        if ($s.Name -eq 'older') { $type = 'Replica' }
        if ($s.Name -eq 'newer') { $type = 'AppConsistentReplica' }
        Add-Member -InputObject $s -NotePropertyName SnapshotType -NotePropertyValue ([Microsoft.HyperV.PowerShell.SnapshotType]$type) -Force
    }
    $r = Invoke-Rp 'replica_recovery_points' @{ vmId = ([string]$vm.Id).ToLowerInvariant() }
    Check 'mode' $r.data.mode 'replica'
    Check 'the points' @($r.data.points | ForEach-Object { $_.name }) @('newer', 'older')
    Check 'their types' @($r.data.points | ForEach-Object { $_.type }) @('app_consistent_replica', 'replica')
    Set-StandInReplication $vm 'Replicating' 'Primary'
    Check 'a primary has none' @((Invoke-Rp 'replica_recovery_points' @{ vmId = ([string]$vm.Id).ToLowerInvariant() }).data.points).Count 0
    Check 'nothing was changed' @(Get-RpCalls).Count 0
}

# --- replica_failover_test
Case 'a test failover starts only from a healthy replica, and ends only where there is a test machine' 'standin' {
    Reset-StandIn  # the model keeps the earlier cases' VMs; a test_replica left among them would hide "no test machine to remove"
    $vm = New-RpVm 'Replicating' 'Replica'
    $r = Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'start' })
    Check-True 'started' ($r.ok -eq $true)
    Check 'one call' @(Get-RpCalls) @('Start-VMFailover')
    $vm = New-RpVm 'Replicating' 'Replica' 'Critical'
    Check 'a critical replica' (Get-HvCode (Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'start' }))) 'replica_critical'
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'a primary' (Get-HvCode (Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'start' }))) 'replica_state'
    $vm = New-RpVm 'FailedOver' 'Replica'
    Check 'a failed over replica' (Get-HvCode (Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'start' }))) 'replica_state'
    Check 'no call after a refusal' @(Get-RpCalls).Count 0
    $vm = New-RpVm 'Replicating' 'Replica'
    Check 'no test machine to remove' (Get-HvCode (Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'stop' }))) 'replica_no_test'
    Check 'nothing was called' @(Get-RpCalls).Count 0
    $test = Hyper-V\New-VM -Name (New-HvName 'rptest') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'rp-test')
    Set-StandInReplication $test 'Replicating' 'TestReplica'
    Check-True 'removed' ((Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'stop' })).ok -eq $true)
    Check 'Stop-VMFailover on the replica' @(Get-RpCalls) @('Stop-VMFailover')
    Check 'a mode that is neither' (Get-HvCode (Invoke-Rp 'replica_failover_test' (Get-RpVmParams $vm @{ mode = 'remove' }))) 'invalid_params'
}

# --- the operations' start scripts refuse before they start anything (the runner is not needed to see it)
Case 'replica_enable refuses what is not a VM without replication, a server that is this computer, and an interval that is not offered' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'a replicating VM' (Get-HvCode (Invoke-Rp 'replica_enable' (Get-RpVmParams $vm @{ replicaServer = 'hv2.corp.example'; opId = [guid]::NewGuid().ToString() }))) 'replica_state'
    $vm = New-RpVm 'Disabled' 'None' 'NotApplicable'
    Check 'this computer' (Get-HvCode (Invoke-Rp 'replica_enable' (Get-RpVmParams $vm @{ replicaServer = ([Environment]::MachineName + '.corp.example'); opId = [guid]::NewGuid().ToString() }))) 'replica_same_host'
    Check 'a 10 second interval' (Get-HvCode (Invoke-Rp 'replica_enable' (Get-RpVmParams $vm @{ replicaServer = 'hv2'; frequencySeconds = '10'; opId = [guid]::NewGuid().ToString() }))) 'invalid_params'
    Check 'no server' (Get-HvCode (Invoke-Rp 'replica_enable' (Get-RpVmParams $vm @{ opId = [guid]::NewGuid().ToString() }))) 'invalid_params'
    Check 'nothing was called' @(Get-RpCalls).Count 0
}
Case 'replica_failover_planned and replica_reverse refuse a state the table does not allow, before anything starts' 'standin' {
    $op = { [guid]::NewGuid().ToString() }
    $vm = New-RpVm 'Replicating' 'Replica'
    Check 'prepare on a replica' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'prepare'; opId = (& $op) }))) 'replica_state'
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'cancel when nothing is prepared' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'cancel'; opId = (& $op) }))) 'replica_state'
    $vm = New-RpVm 'Replicating' 'Primary' 'Critical'
    Check 'prepare from a critical replication' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'prepare'; opId = (& $op) }))) 'replica_critical'
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'switch over on a primary' (Get-HvCode (Invoke-Rp 'replica_reverse' (Get-RpVmParams $vm @{ switchOver = $true; opId = (& $op) }))) 'replica_state'
    $vm = New-RpVm 'Replicating' 'Replica'
    Check 'reverse before a failover' (Get-HvCode (Invoke-Rp 'replica_reverse' (Get-RpVmParams $vm @{ switchOver = $false; opId = (& $op) }))) 'replica_state'
    $vm = New-RpVm 'FailedOver' 'Replica'
    Check 'switch over after it' (Get-HvCode (Invoke-Rp 'replica_reverse' (Get-RpVmParams $vm @{ switchOver = $true; opId = (& $op) }))) 'replica_state'
    Check 'a reverse that does not say whether to switch' (Get-HvCode (Invoke-Rp 'replica_reverse' (Get-RpVmParams $vm @{ opId = (& $op) }))) 'invalid_params'
    Check 'nothing was called' @(Get-RpCalls).Count 0
}
Case 'replica_configure_host refuses without the firewall rule, with another port, and for a folder that is not there' 'standin' {
    Reset-StandInReplication
    $folder = New-HvFolder 'rp-cfg'
    $q = @{ device = 'HV2'; primaryServer = 'hv1.corp.example'; storagePath = $folder; opId = [guid]::NewGuid().ToString() }
    Set-StandInFirewallRule $false $false
    Check 'no rule' (Get-HvCode (Invoke-Rp 'replica_configure_host' $q)) 'replica_firewall_missing'
    Set-StandInFirewallRule $true $false
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -KerberosAuthenticationPort 8080
    Reset-StandInReplicationCalls
    Check 'another port' (Get-HvCode (Invoke-Rp 'replica_configure_host' $q)) 'replica_port_differs'
    Reset-StandInReplication
    $q2 = @{ device = 'HV2'; primaryServer = 'hv1.corp.example'; storagePath = (Join-Path $folder 'nope'); opId = [guid]::NewGuid().ToString() }
    Check 'a folder that is not there' (Get-HvCode (Invoke-Rp 'replica_configure_host' $q2)) 'not_found'
    $q3 = @{ device = 'HV2'; primaryServer = ([Environment]::MachineName); storagePath = $folder; opId = [guid]::NewGuid().ToString() }
    Check 'this computer as the primary' (Get-HvCode (Invoke-Rp 'replica_configure_host' $q3)) 'replica_same_host'
    Check 'nothing was changed' @(Get-RpCalls).Count 0
}

# --- replica_unconfigure_host: the plan, the step and its Roll back
function Set-RpReceiver([string]$TrustGroup = 'EasyRMM') {
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -KerberosAuthenticationPort 80
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'hv1.corp.example' -ReplicaStorageLocation 'D:\Replicas' -TrustGroup $TrustGroup
    Set-StandInFirewallRule $true $true
    Reset-StandInReplicationCalls
}
function New-RpStopEntry($Made) {
    return [pscustomobject]@{ opId = [guid]::NewGuid().ToString(); params = [pscustomobject]@{ before = $Made.before; plan = $Made.plan }; outputs = @(); steps = @() }
}
Case 'stop receiving: removes EasyRMM''s primary, turns the rule and the server off, and Roll back puts them back' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    Set-RpReceiver
    $E = New-RpStopEntry (New-RpStopPlan $false)
    Check 'not done yet' (Test-Step-replica_unconfigure-unconfigure $E $null $null) 'notdone'
    $null = Invoke-Step-replica_unconfigure-unconfigure $E $null $null
    Check 'done' (Test-Step-replica_unconfigure-unconfigure $E $null $null) 'done'
    Check 'the calls, the server last' @(Get-RpCalls) @('Remove-VMReplicationAuthorizationEntry', 'Disable-NetFirewallRule', 'Set-VMReplicationServer')
    Check 'the server is off' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $false
    Undo-replica_undo_unconfigure $E $null $null
    Check 'the server is on again' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $true
    Check 'the primary is back' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Check 'the rule is on again' (Get-RpFirewallRule).Enabled 'True'
}
Case 'stop receiving: a computer that does not receive is left alone' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    $E = New-RpStopEntry (New-RpStopPlan $false)
    Check 'done already' (Test-Step-replica_unconfigure-unconfigure $E $null $null) 'done'
    $null = Invoke-Step-replica_unconfigure-unconfigure $E $null $null
    Undo-replica_undo_unconfigure $E $null $null
    Check 'no call' @(Get-RpCalls).Count 0
}
Case 'stop receiving: somebody else''s primary keeps the server and the rule; a server EasyRMM did not set up is refused' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    Set-RpReceiver
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'other.corp.example' -ReplicaStorageLocation 'D:\Other' -TrustGroup 'Mine'
    Reset-StandInReplicationCalls
    $null = Invoke-Step-replica_unconfigure-unconfigure (New-RpStopEntry (New-RpStopPlan $false)) $null $null
    Check 'only its own primary goes' @(Get-RpCalls) @('Remove-VMReplicationAuthorizationEntry')
    Check 'the other stays' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Check 'the server stays on' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $true
    Check 'not ours' (Get-Stop { New-RpStopPlan $false }).code 'replica_not_ours'
}
Case 'stop receiving: a server EasyRMM did not set up is only turned off, when the operator says so, and Roll back turns it on again' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    Set-RpReceiver 'Mine'
    Check 'refused without the confirmation' (Get-HvCode (Invoke-Rp 'replica_unconfigure_host' @{ device = 'HV2'; opId = [guid]::NewGuid().ToString() })) 'replica_not_ours'
    Check 'nothing was changed' @(Get-RpCalls).Count 0
    $E = New-RpStopEntry (New-RpStopPlan $true)
    Check 'not done yet' (Test-Step-replica_unconfigure-unconfigure $E $null $null) 'notdone'
    $null = Invoke-Step-replica_unconfigure-unconfigure $E $null $null
    Check 'done' (Test-Step-replica_unconfigure-unconfigure $E $null $null) 'done'
    Check 'only the server' @(Get-RpCalls) @('Set-VMReplicationServer')
    Check 'it is off' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $false
    Check 'the primary stays' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Check 'the rule stays' (Get-RpFirewallRule).Enabled 'True'
    Undo-replica_undo_unconfigure $E $null $null
    Check 'on again' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $true
    Check 'no other call' @(Get-RpCalls) @('Set-VMReplicationServer', 'Set-VMReplicationServer')
    # A replica still comes first, whatever was confirmed.
    $null = New-RpVm 'Replicating' 'Replica'
    Set-RpReceiver 'Mine'
    Check 'a replica in the way' (Get-Stop { New-RpStopPlan $true }).code 'replica_vms_receiving'
}
Case 'stop receiving: refused while a replica, or a prepared primary, needs this computer, naming it' 'standin' {
    foreach ($x in @(@('Replicating', 'Replica'), @('FailedOver', 'Replica'), @('PreparedForFailover', 'Primary'))) {
        Reset-StandIn
        $vm = New-RpVm $x[0] $x[1]
        Set-RpReceiver
        $r = Invoke-Rp 'replica_unconfigure_host' @{ device = 'HV2'; opId = [guid]::NewGuid().ToString() }
        Check ('refused for ' + $x[1] + '/' + $x[0]) (Get-HvCode $r) 'replica_vms_receiving'
        Check-True 'names the machine' (([string]$r.error.message).Contains([string]$vm.Name))
        Check 'nothing was changed' @(Get-RpCalls).Count 0
    }
}

Case 'stop receiving: what the set-up found in the journal decides what goes back' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    Use-HvModelHost 'A'
    try {
        Initialize-OpRegistry
        $add = {
            param([string]$Kind, [string]$State, [string]$At, [bool]$Enabled, [bool]$Rule)
            $id = [guid]::NewGuid().ToString()
            $e = @{ opId = $id; kind = $Kind; state = $State; createdAt = $At; params = @{ before = @{ enabled = $Enabled; authentication = 'kerberos'; port = 80; entryExisted = $false; firewallEnabled = $Rule } } }
            New-OpSubKey ('Ops\' + $id)
            Set-OpValue ('Ops\' + $id) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 6)
        }
        & $add 'replica_configure' 'succeeded' '2026-12-01T10:00:00Z' $true $true
        & $add 'replica_unconfigure' 'succeeded' '2026-12-02T10:00:00Z' $true $true
        Check 'nothing since the last stop' ($null -eq (Get-RpOriginal)) $true
        & $add 'replica_configure' 'rolled_back' '2026-12-03T10:00:00Z' $true $true
        Check 'a rolled back set-up does not count' ($null -eq (Get-RpOriginal)) $true
        & $add 'replica_configure' 'succeeded' '2026-12-04T10:00:00Z' $false $false
        & $add 'replica_configure' 'succeeded' '2026-12-05T10:00:00Z' $true $true
        Check 'the set-up that found the server off' (Get-RpOriginal).enabled $false
        # The server was on before every set-up: it stays on, and the rule that was off goes off again.
        & $add 'replica_unconfigure' 'succeeded' '2026-12-06T10:00:00Z' $true $true
        & $add 'replica_configure' 'succeeded' '2026-12-07T10:00:00Z' $true $false
        Set-RpReceiver
        $made = New-RpStopPlan $false
        Check 'the server stays on' $made.plan.serverOff $false
        Check 'the rule goes off' $made.plan.ruleOff $true
    } finally {
        Remove-HvModelHosts
    }
}

Case 'stop receiving: an old set-up in the journal does not make a server set up by hand EasyRMM''s' 'standin' {
    Reset-StandIn
    Reset-StandInReplication
    Use-HvModelHost 'A'
    try {
        Initialize-OpRegistry
        $id = [guid]::NewGuid().ToString()
        $e = @{ opId = $id; kind = 'replica_configure'; state = 'succeeded'; createdAt = '2026-12-01T10:00:00Z'; params = @{ before = @{ enabled = $false; authentication = '0'; port = 80; entryExisted = $false; firewallEnabled = $false } } }
        New-OpSubKey ('Ops\' + $id)
        Set-OpValue ('Ops\' + $id) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 6)
        Set-RpReceiver 'Mine'
        Check 'asked, not undone' (Get-Stop { New-RpStopPlan $false }).code 'replica_not_ours'
        $made = New-RpStopPlan $true
        Check 'only the server' @($made.plan.notOurs, $made.plan.serverOff, $made.plan.ruleOff, @($made.plan.remove).Count) @($true, $true, $false, 0)
        $null = Invoke-Step-replica_unconfigure-unconfigure (New-RpStopEntry $made) $null $null
        Check 'the calls' @(Get-RpCalls) @('Set-VMReplicationServer')
    } finally {
        Remove-HvModelHosts
    }
}

# --- the steps (as the runner calls them)
Case 'configure: the step turns on Kerberos over HTTP, authorizes the primary and the one firewall rule, and Roll back puts it back' 'standin' {
    Reset-StandInReplication
    $E = [pscustomobject]@{ opId = [guid]::NewGuid().ToString(); params = [pscustomobject]@{ primaryServer = 'hv1.corp.example'; storagePath = (New-HvFolder 'rp-st')
            before = [pscustomobject]@{ enabled = $false; authentication = 'kerberos'; port = 80; entryExisted = $false; firewallEnabled = $false } }; outputs = @(); steps = @() }
    Check 'not done yet' (Test-Step-replica_configure-configure $E $null $null) 'notdone'
    $null = Invoke-Step-replica_configure-configure $E $null $null
    Check 'done' (Test-Step-replica_configure-configure $E $null $null) 'done'
    Check 'only the replication server, the entry and the rule were touched' @(Get-RpCalls) @('Set-VMReplicationServer', 'New-VMReplicationAuthorizationEntry', 'Enable-NetFirewallRule')
    # a second run adds nothing (an entry is made once)
    $null = Invoke-Step-replica_configure-configure $E $null $null
    Check 'one entry' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Undo-replica_undo_configure $E $null $null
    Check 'the entry is gone' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 0
    Check 'the server is off again' (Hyper-V\Get-VMReplicationServer).ReplicationEnabled $false
    Check 'the rule is off again' (Get-RpFirewallRule).Enabled 'False'
}
Case 'configure keeps certificate replication that is set up, and an entry that was there before' 'standin' {
    Reset-StandInReplication
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -AllowedAuthenticationType ([Microsoft.HyperV.PowerShell.RecoveryAuthenticationType]::Certificate)
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'hv1.corp.example' -ReplicaStorageLocation 'D:\Old' -TrustGroup 'Mine'
    $E = [pscustomobject]@{ opId = [guid]::NewGuid().ToString(); params = [pscustomobject]@{ primaryServer = 'hv1.corp.example'; storagePath = (New-HvFolder 'rp-st2')
            before = [pscustomobject]@{ enabled = $true; authentication = 'certificate'; port = 80; entryExisted = $true; firewallEnabled = $true } }; outputs = @(); steps = @() }
    Set-StandInFirewallRule $true $true
    $null = Invoke-Step-replica_configure-configure $E $null $null
    Check 'both kinds are accepted' ([string](Hyper-V\Get-VMReplicationServer).AllowedAuthenticationType) 'CertificateAndKerberos'
    Check 'the entry that was there is not made again' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Check 'its folder is the old one' (Hyper-V\Get-VMReplicationAuthorizationEntry).ReplicaStorageLocation 'D:\Old'
    Undo-replica_undo_configure $E $null $null
    Check 'the entry that was there stays' @(Hyper-V\Get-VMReplicationAuthorizationEntry).Count 1
    Check 'the authentication is back to certificate' ([string](Hyper-V\Get-VMReplicationServer).AllowedAuthenticationType) 'Certificate'
}
Case 'planned failover, first part: the last changes are sent only from a stopped VM that replicates, and Roll back cancels only a prepared failover' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    $E = New-RpEntry $vm @{ mode = 'prepare'; wasRunning = $false }
    Check 'not done' (Test-Step-replica_failover_planned-send_delta $E $null $null) 'notdone'
    $vm.State = [Microsoft.HyperV.PowerShell.VMState]::Running
    Check 'a running VM is refused' (Get-Stop { Invoke-Step-replica_failover_planned-send_delta $E $null $null }).code 'vm_must_be_off'
    $vm.State = [Microsoft.HyperV.PowerShell.VMState]::Off
    $r = Invoke-Step-replica_failover_planned-send_delta $E $null $null
    Check 'it is a work step' $r.work $true
    Check 'nothing was called yet' @(Get-RpCalls).Count 0
    $null = Work-replica_failover_planned-send_delta $E $null $null
    Check 'the last changes were sent once' @(Get-RpCalls) @('Start-VMFailover')
    Check 'the VM is prepared' (Get-RpNow $vm).state 'prepared_for_failover'
    Check 'the effect is seen' (Test-Step-replica_failover_planned-send_delta $E $null $null) 'done'
    # a work task started again (a resume) does not send twice
    $null = Work-replica_failover_planned-send_delta $E $null $null
    Check 'still one call' @(Get-RpCalls).Count 1
    Undo-replica_undo_prepare $E $null $null
    Check 'the preparation was cancelled' (Get-RpNow $vm).state 'replicating'
    Undo-replica_undo_prepare $E $null $null
    Check 'a replication that is not prepared is not touched' @(Get-RpCalls).Count 2
    # not from any other state
    $vm2 = New-RpVm 'Suspended' 'Primary'
    $E2 = New-RpEntry $vm2 @{ mode = 'prepare' }
    Check 'a suspended replication' (Get-Stop { Invoke-Step-replica_failover_planned-send_delta $E2 $null $null }).code 'replica_state'
    Check 'and its work' (Get-Stop { Work-replica_failover_planned-send_delta $E2 $null $null }).code 'replica_state'
    Check 'no call' @(Get-RpCalls).Count 0
}
# The defect found on two real hosts: the reversal needs the old primary to be a replication server that accepts the new primary AND the VM's
# AllowedPrimaryServer to name it. The preparation (on the old primary) does both before anything is switched over.
Case 'planned failover prepare: refuses before anything starts unless this host can receive the reversed replication' 'standin' {
    $op = { [guid]::NewGuid().ToString() }
    $vm = New-RpVm 'Replicating' 'Primary'
    Check 'a host that is not a replication server' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'prepare'; opId = (& $op) }))) 'replica_reverse_not_ready'
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -KerberosAuthenticationPort 80
    Set-StandInFirewallRule $true $true
    Reset-StandInReplicationCalls
    Check 'no authorization entry for the new primary' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'prepare'; opId = (& $op) }))) 'replica_reverse_not_ready'
    Set-StandInFirewallRule $true $false
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'standin-replica.corp.example' -ReplicaStorageLocation 'D:\R' -TrustGroup 'EasyRMM'
    Reset-StandInReplicationCalls
    Check 'the listener rule is off' (Get-HvCode (Invoke-Rp 'replica_failover_planned' (Get-RpVmParams $vm @{ mode = 'prepare'; opId = (& $op) }))) 'replica_reverse_not_ready'
    Check 'nothing was changed' @(Get-RpCalls).Count 0
    Check 'and the VM still runs as the primary' (Get-RpNow $vm).state 'replicating'
}
Case 'planned failover, last preparation step: the VM names the new primary, only while prepared, and the reversal then works end to end' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -KerberosAuthenticationPort 80
    Set-StandInFirewallRule $true $true
    Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer 'standin-replica.corp.example' -ReplicaStorageLocation 'D:\R' -TrustGroup 'EasyRMM'
    Reset-StandInReplicationCalls
    $E = New-RpEntry $vm @{ mode = 'prepare'; wasRunning = $false; reversePrimary = 'standin-replica' }
    Check 'not done' (Test-Step-replica_failover_planned-authorize_reverse $E $null $null) 'notdone'
    Check 'a primary that is not prepared is refused' (Get-Stop { Invoke-Step-replica_failover_planned-authorize_reverse $E $null $null }).code 'replica_state'
    $null = Work-replica_failover_planned-send_delta $E $null $null
    $null = Invoke-Step-replica_failover_planned-authorize_reverse $E $null $null
    Check 'the VM names the new primary as the entry has it' (Hyper-V\Get-VMReplication -VM $vm).AllowedPrimaryServer 'standin-replica.corp.example'
    Check 'the effect is seen' (Test-Step-replica_failover_planned-authorize_reverse $E $null $null) 'done'
    Check 'start, prepare, authorize: nothing else' @(Get-RpCalls) @('Start-VMFailover', 'Set-VMReplication')
    Check 'still prepared and primary' (Get-RpNow $vm).state 'prepared_for_failover'
    # a replica server that is not the one the preparation named is refused
    $bad = New-RpEntry $vm @{ mode = 'prepare'; reversePrimary = 'another-host' }
    Check 'another replica server' (Get-Stop { Invoke-Step-replica_failover_planned-authorize_reverse $bad $null $null }).code 'replica_reverse_not_ready'
    # the other host's half: fail over, then reverse -- which now succeeds, because the first half authorized it
    Move-ReplState $vm 'FailedOverWaitingCompletion' 'Replica'
    $R = New-RpEntry $vm @{ switchOver = $true }
    $null = Invoke-Step-replica_reverse-reverse $R $null $null
    Check 'reversed' (Get-RpNow $vm).mode 'primary'
}
Case 'planned failover: a VM that is off is not shut down, and one that runs is asked, never turned off' 'standin' {
    $vm = New-RpVm 'Replicating' 'Primary'
    $E = New-RpEntry $vm @{ mode = 'prepare'; wasRunning = $true }
    Check 'an off VM skips the step' (Invoke-Step-replica_failover_planned-quiesce $E $null $null).skip $true
    Check 'it is done' (Test-Step-replica_failover_planned-quiesce $E $null $null) 'done'
    $vm.State = [Microsoft.HyperV.PowerShell.VMState]::Running
    Check 'a running VM is not done' (Test-Step-replica_failover_planned-quiesce $E ([pscustomobject]@{ startingAt = (Get-NowText) }) $null) 'notdone'
    Check 'and after a quarter of an hour it is failed, not turned off' (Test-Step-replica_failover_planned-quiesce $E ([pscustomobject]@{ startingAt = ([datetime]::UtcNow.AddMinutes(-20).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) }) $null) 'failed'
    Check 'the VM still runs' ([string]$vm.State) 'Running'
    $rep = New-RpVm 'Replicating' 'Replica'
    $rep.State = [Microsoft.HyperV.PowerShell.VMState]::Running
    Check 'a replica is never prepared' (Get-Stop { Invoke-Step-replica_failover_planned-quiesce (New-RpEntry $rep @{}) $null $null }).code 'replica_state'
}
Case 'planned failover, second part: the replica is failed over only from a replicating replica, then reversed, and a reversal is not undone' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $E = New-RpEntry $vm @{ switchOver = $false }
    Check 'no switch-over asked: the step is skipped' (Invoke-Step-replica_reverse-fail_over $E $null $null).skip $true
    $E = New-RpEntry $vm @{ switchOver = $true }
    Check 'a work step' (Invoke-Step-replica_reverse-fail_over $E $null $null).work $true
    $null = Work-replica_reverse-fail_over $E $null $null
    Check 'one failover, no more' @(Get-RpCalls) @('Start-VMFailover')
    Check 'failed over, waiting for completion' (Get-RpNow $vm).state 'failed_over_waiting_completion'
    Check 'the effect is seen' (Test-Step-replica_reverse-fail_over $E $null $null) 'done'
    $null = Work-replica_reverse-fail_over $E $null $null
    Check 'a work task that runs again does not fail over twice' @(Get-RpCalls).Count 1
    Undo-replica_undo_failover $E $null $null
    Check 'Roll back before the reversal cancels the failover' (Get-RpNow $vm).state 'replicating'
    $null = Work-replica_reverse-fail_over $E $null $null
    # The reversal is refused by Hyper-V (0x80070005) while the old primary's copy of the VM has not named this host as an allowed primary.
    $denied = ''
    try { $null = Invoke-Step-replica_reverse-reverse $E $null $null } catch { $denied = [string]$_.Exception.Message }
    Check-True 'a reversal without the per-VM authorization is refused with access denied' ($denied -like '*0x80070005*')
    Check 'and the VM is still a replica' (Get-RpNow $vm).mode 'replica'
    Hyper-V\Set-VMReplication -VM $vm -AllowedPrimaryServer 'standin-replica'
    $null = Invoke-Step-replica_reverse-reverse $E $null $null
    Check 'reversed: this host is the primary' (Get-RpNow $vm).mode 'primary'
    Check 'the effect is seen' (Test-Step-replica_reverse-reverse $E $null $null) 'done'
    Check 'a reversal cannot be rolled back' (Get-Stop { Undo-replica_undo_reverse $E $null $null }).code 'replica_cannot_undo'
    $calls = @(Get-RpCalls).Count
    Check 'and the failover is not undone after it' (Get-Stop { Undo-replica_undo_failover $E $null $null }).code 'replica_cannot_undo'
    Check 'nothing was called by it' @(Get-RpCalls).Count $calls
    # the other states
    $b = New-RpVm 'Replicating' 'Primary'
    Check 'a primary is not failed over' (Get-Stop { Invoke-Step-replica_reverse-fail_over (New-RpEntry $b @{ switchOver = $true }) $null $null }).code 'replica_state'
    $c = New-RpVm 'Replicating' 'Replica'
    Check 'a reversal before a failover' (Get-Stop { Invoke-Step-replica_reverse-reverse (New-RpEntry $c @{ switchOver = $false }) $null $null }).code 'replica_state'
    Check 'no call' @(Get-RpCalls).Count 0
}
# B1 (the stranding case): the reversal FAILED, so the replica host holds a failed-over copy (mode still replica) and the primary is off and prepared.
# Roll back must go through: the undo of the reversal is a no-op while the mode is replica, and the failover is then cancelled, so the replica
# host is a replica again and the primary can be cancelled. Once the reversal really happened, the undo refuses.
Case 'a reversal that failed is rolled back: the undo of the reversal does nothing while the mode is replica, then the failover is cancelled' 'standin' {
    $vm = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    $E = New-RpEntry $vm @{ switchOver = $true }
    Undo-replica_undo_reverse $E $null $null
    Check 'the undo of the reversal did not refuse and called nothing' @(Get-RpCalls).Count 0
    Check 'still waiting for completion' (Get-RpNow $vm).state 'failed_over_waiting_completion'
    Undo-replica_undo_failover $E $null $null
    Check 'the failover was cancelled' (Get-RpNow $vm).state 'replicating'
    Check 'and the mode is replica again' (Get-RpNow $vm).mode 'replica'
    Check 'by one Stop-VMFailover' @(Get-RpCalls) @('Stop-VMFailover')
    # once the reversal really happened (the mode is primary) it refuses, and the failover is not undone either
    $r = New-RpVm 'Replicating' 'Primary'
    Check 'a reversed replication is not undone' (Get-Stop { Undo-replica_undo_reverse (New-RpEntry $r @{ switchOver = $true }) $null $null }).code 'replica_cannot_undo'
    # a failover that was completed (failed_over) cannot be cancelled either: the way on is the reversal
    $c = New-RpVm 'FailedOver' 'Replica'
    Check 'a completed failover is not undone' (Get-Stop { Undo-replica_undo_failover (New-RpEntry $c @{ switchOver = $true }) $null $null }).code 'replica_cannot_undo'
    Check 'no call' @(Get-RpCalls).Count 0
}
# M5: the work task that runs Start-VMFailover is stopped before a rollback acts, and the rollback waits a minute for Hyper-V to settle; it never
# reads and acts at once on a failover that may still be finishing. (A task that is still running is stopped by Stop-RpWork; here the task was
# stopped already, which is what a second Roll back finds.)
Case 'a rollback does not act on a failover whose work task was stopped a moment ago' 'standin' {
    $vm = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    $E = New-RpEntry $vm @{ switchOver = $true }
    $now = (Get-NowText)
    $young = [pscustomobject]@{ index = 0; work = [pscustomobject]@{ task = 'EasyRMM Hyper-V work x 0'; startedAt = $now; state = 'stopped'; stoppedAt = $now } }
    Check 'a task stopped a moment ago: not settled' (Get-Stop { Undo-replica_undo_failover $E $young $null }).code 'replica_not_settled'
    Check 'nothing was cancelled yet' @(Get-RpCalls).Count 0
    $old = [pscustomobject]@{ index = 0; work = [pscustomobject]@{ task = 'EasyRMM Hyper-V work x 0'; startedAt = $now; state = 'stopped'; stoppedAt = ([datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) } }
    Undo-replica_undo_failover $E $old $null
    Check 'five minutes later the failover is cancelled' (Get-RpNow $vm).state 'replicating'
    # the prepare's work task, the same
    $p = New-RpVm 'PreparedForFailover' 'Primary'
    Reset-StandInReplicationCalls
    Check 'a preparation whose task was stopped a moment ago' (Get-Stop { Undo-replica_undo_prepare (New-RpEntry $p @{ mode = 'prepare' }) $young $null }).code 'replica_not_settled'
    Check 'nothing was called' @(Get-RpCalls).Count 0
}
# F1: the switch-over step on the replica also refuses when it sees the primary still replicating. In a prepared planned failover the primary
# is off and sends this replica nothing more, so a replication that ARRIVED AFTER the failover step began means the preparation was cancelled
# outside EasyRMM and the primary is running again; failing over would raise an out-of-date copy and split the brain. The guard is the
# server's fresh read of the primary; this local check on the replica only adds to it.
Case 'the switch-over refuses when the primary has replicated since the failover began (it is live again)' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $E = New-RpEntry $vm @{ switchOver = $true }
    $step = [pscustomobject]@{ index = 0; startingAt = ([datetime]::UtcNow.AddMinutes(-2).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) }
    # a replication that arrived a minute AFTER the step began: the primary is live
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-1))
    Check 'refused: the primary is live' (Get-Stop { Work-replica_reverse-fail_over $E $step $null }).code 'replica_primary_live'
    Check 'no failover was started' @(Get-RpCalls).Count 0
    # the last replication was BEFORE the step began (the final prepare delta, or nothing since): the switch-over goes on
    Reset-StandInReplicationCalls
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-5))
    $null = Work-replica_reverse-fail_over $E $step $null
    Check 'failed over once' @(Get-RpCalls) @('Start-VMFailover')
    Check 'now failed over, waiting for completion' (Get-RpNow $vm).state 'failed_over_waiting_completion'
}
# F4: a rollback of a failover or a reversal that finds the replication still CHANGING (a transitional state such as RecoveryInProgress) refuses
# replica_not_settled and does nothing -- it never no-ops on such a state, so a failover Hyper-V is still finishing can never slip past the
# rollback and complete behind it (which would raise a copy here while the primary is cancelled = split brain). Only a settled state is acted on.
Case 'a rollback refuses a state that is still changing, rather than a no-op while a failover may still finish' 'standin' {
    foreach ($s in @('RecoveryInProgress', 'Resynchronizing', 'FailbackInProgress', 'WaitingForStartResynchronize')) {
        $vm = New-RpVm $s 'Replica'
        $E = New-RpEntry $vm @{ switchOver = $true }
        Check ('undo-failover not settled in ' + $s) (Get-Stop { Undo-replica_undo_failover $E $null $null }).code 'replica_not_settled'
        Check ('undo-reverse not settled in ' + $s) (Get-Stop { Undo-replica_undo_reverse $E $null $null }).code 'replica_not_settled'
        Check ('nothing was called in ' + $s) @(Get-RpCalls).Count 0
    }
    # a primary whose state is still changing during a preparation rollback is refused too
    $p = New-RpVm 'RecoveryInProgress' 'Primary'
    Check 'undo-prepare not settled while changing' (Get-Stop { Undo-replica_undo_prepare (New-RpEntry $p @{ mode = 'prepare' }) $null $null }).code 'replica_not_settled'
    Check 'no call' @(Get-RpCalls).Count 0
    # and a reversal in progress is not read as "not reversed yet" and skipped
    $r = New-RpVm 'FailbackInProgress' 'Primary'
    Check 'undo-reverse not settled when the reversal is in progress' (Get-Stop { Undo-replica_undo_reverse (New-RpEntry $r @{ switchOver = $true }) $null $null }).code 'replica_not_settled'
}
Case 'enable: the first copy starts only from a VM whose replication is ready, and Roll back turns the replication off again' 'standin' {
    $vm = New-RpVm 'ReadyForInitialReplication' 'Primary'
    $E = New-RpEntry $vm @{ replicaServer = 'hv2'; frequencySeconds = 300; recoveryPoints = 0; compression = $true }
    Check 'not started' (Test-Step-replica_enable-start_initial $E $null $null) 'notdone'
    $null = Invoke-Step-replica_enable-start_initial $E $null $null
    Check 'one call' @(Get-RpCalls) @('Start-VMInitialReplication')
    Check 'started' (Test-Step-replica_enable-start_initial $E $null $null) 'done'
    $null = Invoke-Step-replica_enable-start_initial $E $null $null
    Check 'a resume does not start it twice' @(Get-RpCalls).Count 1
    Undo-replica_undo_enable $E $null $null
    Check 'the replication is off' (Get-RpNow $vm).state 'disabled'
    Check 'the VM is still there' @(Hyper-V\Get-VM -Id $vm.Id).Count 1
    $x = New-RpVm 'Suspended' 'Primary'
    Check 'a suspended replication' (Get-Stop { Invoke-Step-replica_enable-start_initial (New-RpEntry $x @{}) $null $null }).code 'replica_state'
    $y = New-RpVm 'Replicating' 'Primary'
    Check 'the step that turns it on refuses a VM that has it' (Get-Stop { Invoke-Step-replica_enable-enable (New-RpEntry $y @{ replicaServer = 'hv2'; frequencySeconds = 300; recoveryPoints = 0; compression = $true }) $null $null }).code 'replica_state'
}
Case 'no step of the package deletes, turns a VM off or removes one: a roll back of every kind leaves the VM registered' 'standin' {
    $vm = New-RpVm 'PreparedForFailover' 'Primary'
    $E = New-RpEntry $vm @{ wasRunning = $false }
    Undo-replica_undo_prepare $E $null $null
    Undo-replica_undo_quiesce $E $null $null
    Check 'the VM is registered' @(Hyper-V\Get-VM -Id $vm.Id).Count 1
    Check 'only Stop-VMFailover was called' @(Get-RpCalls) @('Stop-VMFailover')
}

# --- the unplanned failover (ADR-0115 section 6.2, W3-7b). Spike S9 on two real hosts: a replica whose primary is down still shows Replicating;
# Start-VMFailover leaves FailedOverWaitingCompletion; Stop-VMFailover goes back to Replicating; Complete-VMFailover leaves FailedOver and removes
# every recovery point; after the old copy is removed, the reversal leaves the new primary ReadyForInitialReplication.
function Get-RpStep([int]$Minutes) { return [pscustomobject]@{ index = 0; startingAt = ([datetime]::UtcNow.AddMinutes(-$Minutes).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')) } }
function Add-RpPoint($Vm, [string]$Name, [string]$Type) {
    Hyper-V\Checkpoint-VM -VM $Vm -SnapshotName $Name
    $s = @(Hyper-V\Get-VMSnapshot -VM $Vm | Where-Object { $_.Name -eq $Name })[0]
    Add-Member -InputObject $s -NotePropertyName SnapshotType -NotePropertyValue ([Microsoft.HyperV.PowerShell.SnapshotType]$Type) -Force
    return $s
}
Case 'the table: an unplanned failover only from a replicating replica; Complete and Roll back only while it waits for completion' 'pure' {
    $snap = { param($m, $s) [pscustomobject]@{ mode = $m; state = $s } }
    Check 'from a replicating replica (S9: a replica of a dead primary still shows Replicating)' (Test-RpAllowed 'failover_unplanned' (& $snap 'replica' 'replicating')) $true
    Check 'not from a suspended replica' (Test-RpAllowed 'failover_unplanned' (& $snap 'replica' 'suspended')) $false
    Check 'not from a replica in error' (Test-RpAllowed 'failover_unplanned' (& $snap 'replica' 'error')) $false
    Check 'not from a primary' (Test-RpAllowed 'failover_unplanned' (& $snap 'primary' 'replicating')) $false
    Check 'not twice' (Test-RpAllowed 'failover_unplanned' (& $snap 'replica' 'failed_over_waiting_completion')) $false
    Check 'complete while waiting' (Test-RpAllowed 'failover_complete' (& $snap 'replica' 'failed_over_waiting_completion')) $true
    Check 'not complete twice' (Test-RpAllowed 'failover_complete' (& $snap 'replica' 'failed_over')) $false
    Check 'roll back while waiting' (Test-RpAllowed 'failover_rollback' (& $snap 'replica' 'failed_over_waiting_completion')) $true
    Check 'no roll back once completed' (Test-RpAllowed 'failover_rollback' (& $snap 'replica' 'failed_over')) $false
    Check 'no roll back of a replica that replicates' (Test-RpAllowed 'failover_rollback' (& $snap 'replica' 'replicating')) $false
    Check 'what a replicating replica may do' @(Get-RpAllowedList (& $snap 'replica' 'replicating')) @('failover_switch', 'failover_test_start', 'failover_test_stop', 'failover_unplanned', 'remove')
}
Case 'unplanned failover step: only for the primary the server found down, never after a replication that arrived since, and once' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $step = Get-RpStep 2
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-30))
    Check 'another primary: refused' (Get-Stop { Work-replica_failover_unplanned-fail_over (New-RpEntry $vm @{ primaryServer = 'another-host' }) $step $null }).code 'replica_peer_mismatch'
    Check 'no primary named: refused' (Get-Stop { Work-replica_failover_unplanned-fail_over (New-RpEntry $vm @{ primaryServer = '' }) $step $null }).code 'replica_peer_mismatch'
    Check 'nothing was called' @(Get-RpCalls).Count 0
    $E = New-RpEntry $vm @{ primaryServer = 'STANDIN-PRIMARY.contoso.test' }
    Check 'a work step' (Invoke-Step-replica_failover_unplanned-fail_over $E $step $null).work $true
    Check 'not done yet' (Test-Step-replica_failover_unplanned-fail_over $E $step $null) 'notdone'
    # a replication that arrived after the step began: the primary is not down
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-1))
    Check 'a primary that replicated a minute ago: refused' (Get-Stop { Work-replica_failover_unplanned-fail_over $E $step $null }).code 'replica_primary_live'
    Check 'still nothing was called' @(Get-RpCalls).Count 0
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-30))
    $null = Work-replica_failover_unplanned-fail_over $E $step $null
    Check 'one failover to the latest point' @(Get-RpCalls) @('Start-VMFailover')
    Check 'failed over, waiting for completion' (Get-RpNow $vm).state 'failed_over_waiting_completion'
    Check 'the effect is seen' (Test-Step-replica_failover_unplanned-fail_over $E $step $null) 'done'
    $null = Work-replica_failover_unplanned-fail_over $E $step $null
    Check 'a work task that runs again does not fail over twice' @(Get-RpCalls).Count 1
    Check 'an Invoke-Step of a VM that failed over refuses' (Get-Stop { Invoke-Step-replica_failover_unplanned-fail_over $E $step $null }).code 'replica_state'
    Undo-replica_undo_failover $E $null $null
    Check 'Roll back of the interrupted step cancels the failover' (Get-RpNow $vm).state 'replicating'
    Check 'by one Stop-VMFailover' @(Get-RpCalls) @('Start-VMFailover', 'Stop-VMFailover')
    $p = New-RpVm 'Replicating' 'Primary'
    Check 'a primary is not failed over this way' (Get-Stop { Work-replica_failover_unplanned-fail_over (New-RpEntry $p @{ primaryServer = 'standin-primary' }) $step $null }).code 'replica_state'
    Check 'no call' @(Get-RpCalls).Count 0
}
Case 'unplanned failover to an older recovery point: only a point of the Replica types that is still there' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $older = Add-RpPoint $vm 'older' 'Replica'
    $null = Add-RpPoint $vm 'newer' 'AppConsistentReplica'
    $plain = Add-RpPoint $vm 'standard' 'Standard'
    Set-StandInLastReplication ([datetime]::UtcNow.AddMinutes(-30))
    $step = Get-RpStep 2
    Check 'a standard checkpoint is not a recovery point' (Get-Stop { Work-replica_failover_unplanned-fail_over (New-RpEntry $vm @{ primaryServer = 'standin-primary'; recoveryPointId = ([string]$plain.Id) }) $step $null }).code 'recovery_point_missing'
    Check 'a point that is gone' (Get-Stop { Work-replica_failover_unplanned-fail_over (New-RpEntry $vm @{ primaryServer = 'standin-primary'; recoveryPointId = [guid]::NewGuid().ToString() }) $step $null }).code 'recovery_point_missing'
    Check 'nothing was called' @(Get-RpCalls).Count 0
    $null = Work-replica_failover_unplanned-fail_over (New-RpEntry $vm @{ primaryServer = 'standin-primary'; recoveryPointId = ([string]$older.Id).ToUpperInvariant() }) $step $null
    Check 'failed over to that point' @(Get-RpCalls) @('Start-VMFailover(-VMRecoverySnapshot)')
    Check 'waiting for completion' (Get-RpNow $vm).state 'failed_over_waiting_completion'
}
Case 'unplanned failover start step: skipped unless asked, and a VM that does not run after three minutes fails the step' 'standin' {
    $vm = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    Check 'not asked: skipped' (Invoke-Step-replica_failover_unplanned-start (New-RpEntry $vm @{ startVm = $false }) (Get-RpStep 0) $null).skip $true
    $E = New-RpEntry $vm @{ startVm = $true }
    Check 'a minute after the start: not done' (Test-Step-replica_failover_unplanned-start $E (Get-RpStep 1) $null) 'notdone'
    Check 'five minutes after the start and still off: failed' (Test-Step-replica_failover_unplanned-start $E (Get-RpStep 5) $null) 'failed'
    Hyper-V\Start-VM -VM $vm
    Check 'running: done' (Test-Step-replica_failover_unplanned-start $E (Get-RpStep 5) $null) 'done'
    Check 'a running VM is not started again' (Invoke-Step-replica_failover_unplanned-start $E (Get-RpStep 0) $null).skip $true
    Check 'no replication call' @(Get-RpCalls).Count 0
}
Case 'protect again: after the old copy is removed the reversal waits for its first copy, and start_initial starts it once' 'standin' {
    $vm = New-RpVm 'FailedOver' 'Replica'
    Set-StandInReverseState 'ReadyForInitialReplication'
    Hyper-V\Set-VMReplication -VM $vm -AllowedPrimaryServer 'standin-replica'
    Reset-StandInReplicationCalls
    $E = New-RpEntry $vm @{ switchOver = $false }
    $null = Invoke-Step-replica_reverse-reverse $E $null $null
    Check 'reversed: this host is the primary' (Get-RpNow $vm).mode 'primary'
    Check 'waiting for the first copy (S9)' (Get-RpNow $vm).state 'ready_for_initial_replication'
    Check 'the first copy has not started' (Test-Step-replica_reverse-start_initial $E $null $null) 'notdone'
    $null = Invoke-Step-replica_reverse-start_initial $E $null $null
    Check 'the first copy started' (Get-RpNow $vm).state 'initial_replication_in_progress'
    Check 'the effect is seen' (Test-Step-replica_reverse-start_initial $E $null $null) 'done'
    Check 'again: skipped' (Invoke-Step-replica_reverse-start_initial $E $null $null).skip $true
    Check 'one reversal and one first copy' @(Get-RpCalls) @('Set-VMReplication', 'Start-VMInitialReplication')
    # after a planned failover the reversal replicates at once: nothing to start
    $y = New-RpVm 'Replicating' 'Primary'
    Check 'a reversal that replicates: skipped' (Invoke-Step-replica_reverse-start_initial (New-RpEntry $y @{ switchOver = $true }) $null $null).skip $true
    $z = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    Check 'a replica that was not reversed: refused' (Get-Stop { Invoke-Step-replica_reverse-start_initial (New-RpEntry $z @{ switchOver = $false }) $null $null }).code 'replica_state'
    Check 'no call' @(Get-RpCalls).Count 0
}
Case 'replica_failover_unplanned refuses before anything starts: no primary from the server, another primary, a point that is gone, a primary' 'standin' {
    $vm = New-RpVm 'Replicating' 'Replica'
    $op = [guid]::NewGuid().ToString()
    Check 'no primary from the server' (Get-HvCode (Invoke-Rp 'replica_failover_unplanned' (Get-RpVmParams $vm @{ opId = $op }))) 'invalid_params'
    Check 'another primary' (Get-HvCode (Invoke-Rp 'replica_failover_unplanned' (Get-RpVmParams $vm @{ opId = $op; _primaryServer = 'another-host' }))) 'replica_peer_mismatch'
    Check 'a point that is gone' (Get-HvCode (Invoke-Rp 'replica_failover_unplanned' (Get-RpVmParams $vm @{ opId = $op; _primaryServer = 'standin-primary'; recoveryPointId = [guid]::NewGuid().ToString() }))) 'recovery_point_missing'
    $p = New-RpVm 'Replicating' 'Primary'
    Check 'a primary' (Get-HvCode (Invoke-Rp 'replica_failover_unplanned' (Get-RpVmParams $p @{ opId = $op; _primaryServer = 'standin-primary' }))) 'replica_state'
    Check 'nothing was called' @(Get-RpCalls).Count 0
    Check 'the replica still replicates' (Get-RpNow $vm).state 'replicating'
}
Case 'Complete makes the failover final and removes the recovery points; Roll back cancels it; each only while it waits for completion' 'standin' {
    $vm = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    $null = Add-RpPoint $vm 'point' 'Replica'
    $r = Invoke-Rp 'replica_failover_complete' (Get-RpVmParams $vm)
    if ($r.ok -ne $true) { throw "complete refused: $($r.error.code): $($r.error.message)" }
    Check 'one Complete-VMFailover' @(Get-RpCalls) @('Complete-VMFailover')
    Check 'failed over' (Get-RpNow $vm).state 'failed_over'
    Check 'the recovery points are gone (S9)' @(Hyper-V\Get-VMSnapshot -VM $vm | Where-Object { [string](Get-Prop $_ 'SnapshotType') -eq 'Replica' }).Count 0
    Check 'a completed failover cannot be rolled back' (Get-HvCode (Invoke-Rp 'replica_failover_rollback' (Get-RpVmParams $vm))) 'replica_state'
    Check 'nor completed twice' (Get-HvCode (Invoke-Rp 'replica_failover_complete' (Get-RpVmParams $vm))) 'replica_state'
    $w = New-RpVm 'FailedOverWaitingCompletion' 'Replica'
    $r = Invoke-Rp 'replica_failover_rollback' (Get-RpVmParams $w)
    if ($r.ok -ne $true) { throw "roll back refused: $($r.error.code): $($r.error.message)" }
    Check 'one Stop-VMFailover' @(Get-RpCalls) @('Stop-VMFailover')
    Check 'a replica that replicates again' (Get-RpNow $w).state 'replicating'
    $x = New-RpVm 'Replicating' 'Replica'
    Check 'no Complete of a replica that was not failed over' (Get-HvCode (Invoke-Rp 'replica_failover_complete' (Get-RpVmParams $x))) 'replica_state'
    Check 'no Roll back of it either' (Get-HvCode (Invoke-Rp 'replica_failover_rollback' (Get-RpVmParams $x))) 'replica_state'
    Check 'nothing was called' @(Get-RpCalls).Count 0
}
