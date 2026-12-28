# WP-R: the steps of the replica package's four operations (ADR-0099 section 1b.5; contract section 6.6; ADR-0117). The runner imports this file by
# its SHA-256 and calls Invoke-Step-<kind>-<step>, Test-Step-..., Work-<kind>-<step>, Undo-<rollback> and Get-Safe-<kind>. It runs as SYSTEM in the
# runner, which has no $p: nothing here reads a request parameter; the values the request carried are in the entry's params.
#
# What these steps keep to:
#   * the VM is found by its ID and its REAL replication is read again before every change, and only the table's transitions are made;
#   * a restart of the host is an interruption: the runner starts nothing after it, and Resume asks each step's Test-Step first;
#   * the long calls (the last delta of a planned failover, the failover itself) run in a work task of the runner, never in its loop;
#   * nothing is deleted, no file is recorded as a leftover, and a VM is never removed: the only removal is Remove-VMReplication, and
#     Stop-VMFailover (which Hyper-V itself uses to end a test failover or a prepared one).

# ==== replica rules (WP-R): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares it ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
# One row is "<action>|<mode>|<state>": the action may start when the VM's replication mode and state are these (enum names in snake
# case). Anything not listed is refused. The same rows are in table.go.
function Get-RpTable {
    return @(
        'enable|none|disabled',
        'failover_test_start|replica|replicating',
        'failover_test_stop|replica|replicating',
        'failover_prepare|primary|replicating',
        'failover_cancel|primary|prepared_for_failover',
        'failover_switch|replica|replicating',
        'failover_unplanned|replica|replicating',
        'failover_complete|replica|failed_over_waiting_completion',
        'failover_rollback|replica|failed_over_waiting_completion',
        'reverse|replica|failed_over_waiting_completion',
        'reverse|replica|failed_over',
        'suspend|primary|replicating',
        'resume|primary|suspended',
        'resume|primary|error',
        'resync|primary|resynchronize_suspended',
        'remove|primary|ready_for_initial_replication',
        'remove|primary|initial_replication_in_progress',
        'remove|primary|waiting_for_initial_replication',
        'remove|primary|replicating',
        'remove|primary|suspended',
        'remove|primary|error',
        'remove|primary|resynchronize_suspended',
        'remove|replica|waiting_for_initial_replication',
        'remove|replica|replicating',
        'remove|replica|suspended',
        'remove|replica|error',
        'remove|replica|resynchronize_suspended',
        'remove|replica|failed_over'
    )
}
# The VM's REAL replication, read from Hyper-V now by the VM's ID (a fresh read each time): {vm, id, state, mode, health}.
function Get-RpSnapshot([string]$VmId) {
    $g = [guid]::Empty
    if (-not [guid]::TryParse($VmId, [ref]$g)) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $found = @(Hyper-V\Get-VM -Id $g -ErrorAction SilentlyContinue)
    if ($found.Count -ne 1) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $v = $found[0]
    return [pscustomobject][ordered]@{
        vm = $v
        id = (ConvertTo-GuidText $v.Id)
        state = (ConvertTo-EnumText (Get-Prop $v 'ReplicationState'))
        mode = (ConvertTo-EnumText (Get-Prop $v 'ReplicationMode'))
        health = (ConvertTo-EnumText (Get-Prop $v 'ReplicationHealth'))
    }
}
function Test-RpAllowed([string]$Action, $Snap) {
    return (@(Get-RpTable) -contains ($Action + '|' + [string]$Snap.mode + '|' + [string]$Snap.state))
}
function Assert-RpAllowed([string]$Action, $Snap) {
    if (-not (Test-RpAllowed $Action $Snap)) {
        Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + [string]$Snap.mode + '", state "' + [string]$Snap.state + '", which does not allow this.')
    }
}
# The actions that may start on this snapshot, sorted.
function Get-RpAllowedList($Snap) {
    $out = @()
    foreach ($row in @(Get-RpTable)) {
        $part = $row.Split('|')
        if ($part[1] -eq [string]$Snap.mode -and $part[2] -eq [string]$Snap.state -and $out -notcontains $part[0]) { $out += $part[0] }
    }
    return @($out | Sort-Object)
}
# Hyper-V's own rule for the Kerberos (HTTP) listener, found by its internal name, never by its (translated) display name.
function Get-RpFirewallRule {
    return (@(Get-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction SilentlyContinue) | Select-Object -First 1)
}
function Test-RpRuleEnabled($Rule) {
    $e = Get-Prop $Rule 'Enabled'
    return ($null -ne $e -and $e.ToString() -eq 'True')
}
# The planned switch-over reverses the replication, which makes THIS host (the old primary) the receiver of the new primary's replication. Hyper-V
# lets it do that only when this host is a replication server that accepts the new primary (Kerberos over HTTP port 80, the listener's firewall
# rule, an authorization entry for the new primary) AND the virtual machine itself names the new primary as allowed (its AllowedPrimaryServer).
# The entry for the new primary, found the way Hyper-V names it (the full name, or the same first label), or $null.
function Find-RpReverseEntry([string]$Server) {
    $short = $Server.Split('.')[0]
    foreach ($e in @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue)) {
        $n = [string](Get-Prop $e 'AllowedPrimaryServer')
        if ($n -ne '' -and ($n.Equals($Server, [StringComparison]::OrdinalIgnoreCase) -or $n.Split('.')[0].Equals($short, [StringComparison]::OrdinalIgnoreCase))) { return $e }
    }
    return $null
}
# Refuses (replica_reverse_not_ready) unless this host can receive the reversed replication from $NewPrimary; returns the authorization entry.
function Assert-RpReverseReady([string]$NewPrimary) {
    if ($NewPrimary -eq '') { Stop-With 'replica_reverse_not_ready' 'The replica server of this virtual machine is not known, so the reversed replication cannot be prepared.' }
    $srv = Hyper-V\Get-VMReplicationServer
    $ok = ((Get-Prop $srv 'ReplicationEnabled') -eq $true -and [int](Get-Prop $srv 'KerberosAuthenticationPort') -eq 80 -and (ConvertTo-EnumText (Get-Prop $srv 'AllowedAuthenticationType')).Contains('kerberos'))
    if (-not $ok) { Stop-With 'replica_reverse_not_ready' ('This computer cannot receive the reversed replication: it is not set up as a replication server for Kerberos over HTTP (port 80). Use "Allow this host to receive replicas" on this computer, naming ' + $NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    $rule = Get-RpFirewallRule
    if ($null -eq $rule -or -not (Test-RpRuleEnabled $rule)) { Stop-With 'replica_reverse_not_ready' ('This computer cannot receive the reversed replication: the firewall rule for the Hyper-V Replica HTTP listener is missing or off. Use "Allow this host to receive replicas" on this computer, naming ' + $NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    $entry = Find-RpReverseEntry $NewPrimary
    if ($null -eq $entry) { Stop-With 'replica_reverse_not_ready' ('This computer does not allow ' + $NewPrimary + ' as a primary server, so it cannot receive the reversed replication. Use "Allow this host to receive replicas" on this computer, naming ' + $NewPrimary + ' as the primary, and try again. Nothing was changed.') }
    return $entry
}
# The unplanned failover (ADR-0115 section 6.2): the replica's own primary server, as Hyper-V names it, must be the host the server found to be
# down (the same first label). Otherwise the host named is not this replica's primary, and raising the replica could run a second copy while
# its real primary still runs.
function Assert-RpPrimaryIs($Vm, [string]$Primary) {
    $have = [string](Get-Prop (Hyper-V\Get-VMReplication -VM $Vm -ErrorAction Stop | Select-Object -First 1) 'PrimaryServerName')
    if ($Primary -eq '' -or $have -eq '' -or -not $have.Split('.')[0].Equals($Primary.Split('.')[0], [StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'replica_peer_mismatch' 'This replica''s primary server is not the host that was found to be down, so nothing was started. Name the host this virtual machine replicates from.'
    }
}
# A recovery point of this replica, by its ID: a checkpoint of one of the three Replica types. Hyper-V keeps only the newest ones, so a point
# that was read a while ago may be gone.
function Get-RpRecoveryPoint($Vm, [string]$Id) {
    $g = [guid]::Empty
    if ([guid]::TryParse($Id, [ref]$g)) {
        $want = ConvertTo-GuidText $g
        $types = @('replica', 'app_consistent_replica', 'synced_replica')
        foreach ($s in @(Hyper-V\Get-VMSnapshot -VM $Vm -ErrorAction Stop)) {
            if ((ConvertTo-GuidText $s.Id) -eq $want -and $types -contains (ConvertTo-EnumText (Get-Prop $s 'SnapshotType'))) { return $s }
        }
    }
    Stop-With 'recovery_point_missing' 'The recovery point that was chosen is not on this host any more: Hyper-V keeps only the newest ones. Read the recovery points again and choose one. Nothing was started.'
}
# The virtual machines that still need this computer as a replica server: its replicas, and a primary prepared for a planned failover (the
# switch-over reverses the replication back to this computer).
function Get-RpReceiving {
    $out = @()
    foreach ($v in @(Hyper-V\Get-VM | Sort-Object -Property Name)) {
        $mode = ConvertTo-EnumText (Get-Prop $v 'ReplicationMode')
        $prepared = ($mode -eq 'primary' -and (ConvertTo-EnumText (Get-Prop $v 'ReplicationState')) -eq 'prepared_for_failover')
        if ($mode -eq 'replica' -or $mode -eq 'extended_replica' -or $prepared) { $out += [string]$v.Name }
    }
    return @($out)
}
function Assert-RpNothingReceives {
    $names = @(Get-RpReceiving)
    if ($names.Count -eq 0) { return }
    $shown = (@($names | Select-Object -First 10) -join ', ')
    if ($names.Count -gt 10) { $shown = $shown + ' and ' + [string]($names.Count - 10) + ' more' }
    Stop-With 'replica_vms_receiving' ('This computer still receives replication for: ' + $shown + '. Remove replication from these virtual machines first (finish or cancel a failover that is under way). Nothing was changed.')
}
# The primaries the replication server allows: {primary, storage, trustGroup}. Hyper-V names the folder in one of two properties.
function Get-RpEntryRows {
    $out = @()
    foreach ($a in @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue)) {
        $storage = [string](Get-Prop $a 'ReplicaStorageLocation')
        if ($storage -eq '') { $storage = [string](Get-Prop $a 'ReplicaServerStorageLocation') }
        $out += [pscustomobject]@{ primary = [string](Get-Prop $a 'AllowedPrimaryServer'); storage = $storage; trustGroup = [string](Get-Prop $a 'TrustGroup') }
    }
    return @($out)
}
# ==== end of the shared block ====

function Get-RpParam($E, [string]$Name) { return (Get-Prop $E.params $Name) }
function Get-RpVmId($E) { return (ConvertTo-GuidText (Get-RpParam $E 'vmId')) }
# Whether the VM (by ID) is in this Hyper-V state, the numeric-free way: the enum's name as snake case text.
function Get-RpVmRun([string]$VmId) { return (ConvertTo-EnumText (Get-RpSnapshot $VmId).vm.State) }
# The VM's Msvm_ComputerSystem, picked out of the answer by its ID (a CIM filter is a literal only).
function Get-RpVmSystem([string]$VmId) {
    foreach ($s in @(Get-CimInstance -Namespace 'root\virtualization\v2' -ClassName Msvm_ComputerSystem -Filter "Caption='Virtual Machine'")) {
        if (([string]$s.Name).ToLowerInvariant() -eq $VmId) { return $s }
    }
    return $null
}
# Starts the VM: the request goes to Hyper-V and returns; the step's Test-Step sees the state.
function Start-RpVm([string]$VmId) {
    $sys = Get-RpVmSystem $VmId
    if ($null -eq $sys) { Stop-With 'not_found' 'The virtual machine was not found.' }
    $r = Invoke-CimMethod -InputObject $sys -MethodName RequestStateChange -Arguments @{ RequestedState = [uint16]2 } -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -ne 0 -and $rv -ne 4096) { Stop-ForCimCode $rv }
}
# Asks the guest to shut down (it never turns the VM off, and nothing here escalates to it), and returns at once.
function Start-RpGuestShutdown([string]$VmId) {
    $found = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ShutdownComponent | Where-Object { ([string]$_.SystemName).ToLowerInvariant() -eq $VmId })
    if ($found.Count -ne 1) { Stop-With 'no_integration' 'The virtual machine cannot be asked to shut down: its Shutdown integration service is not answering.' }
    $r = Invoke-CimMethod -InputObject $found[0] -MethodName InitiateShutdown -Arguments @{ Force = $true; Reason = 'EasyRMM' } -ErrorAction Stop
    $rv = [int]$r.ReturnValue
    if ($rv -ne 0 -and $rv -ne 4096) { Stop-ForCimCode $rv }
}
function Get-RpMinutesSince($Time) {
    $t = ConvertTo-UtcTime $Time
    if ($null -eq $t) { return 0 }
    return ([datetime]::UtcNow - $t).TotalMinutes
}
function Get-RpSafe([string]$Code, [string]$Text) { return [pscustomobject]@{ code = $Code; text = $Text } }

# M5: a rollback that comes while the step's work task still runs must not let the late task finish a failover. The task is stopped and removed,
# and the step's work is marked stopped with the time; the rollback is then interrupted, because Hyper-V goes on with what the task began for a
# moment after the task is gone and the runner's loop never waits. A person rolls back again after a minute, and only then is the VM's replication
# read and acted on. A task that will not stop is an interruption too. Nothing here sleeps.
function Stop-RpWork($E, $Step) {
    $w = Get-Prop $Step 'work'
    if ($null -eq $w) { return }
    $name = [string](Get-Prop $w 'task')
    $state = [string](Get-Prop $w 'state')
    if ($state -eq 'running' -and $name -ne '') {
        try { Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue } catch { $null = $_ }
        $t = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        if ($null -ne $t -and [string]$t.State -eq 'Running') { Stop-With 'replica_work_running' 'The work task of this step is still running and did not stop. Nothing was rolled back. Try again in a minute.' }
        try { Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
        $null = Set-OpStep $E ([int]$Step.index) @{ work = [pscustomobject][ordered]@{ task = $name; startedAt = (Get-Prop $w 'startedAt'); state = 'stopped'; stoppedAt = (Get-NowText) } }
        $null = Save-OpEntry $E $false
        Stop-With 'replica_not_settled' 'The failover task was stopped, and Hyper-V needs a minute to finish what it began. Nothing was rolled back yet: roll back again in a minute.'
    }
    if ($state -eq 'stopped' -and (Get-RpMinutesSince (Get-Prop $w 'stoppedAt')) -lt 1) {
        Stop-With 'replica_not_settled' 'The failover task was stopped a moment ago. Nothing was rolled back yet: roll back again in a minute.'
    }
}

# F4: the replication states that are SETTLED (Hyper-V is not in the middle of changing them). A rollback of a failover, a reversal or a
# preparation acts only on a settled state; on anything else -- a transitional state such as recovery_in_progress, or one this runner does not
# know -- it refuses replica_not_settled and the step stays interrupted, so a late change can never slip past a no-op rollback and finish a
# failover behind it (which would raise a copy here while the primary is cancelled). A WHITELIST, so a new or unknown state fails safe (refused).
function Get-RpSettledStates {
    return @('disabled', 'ready_for_initial_replication', 'replicating', 'prepared_for_failover',
        'failed_over_waiting_completion', 'failed_over', 'suspended', 'error', 'resynchronize_suspended')
}
function Test-RpSettled($Snap) { return ((Get-RpSettledStates) -contains [string]$Snap.state) }
function Assert-RpSettled($Snap) {
    if (-not (Test-RpSettled $Snap)) {
        Stop-With 'replica_not_settled' ('The replication is in state "' + [string]$Snap.state + '", which is still changing. Nothing was rolled back yet: try again in a minute, when it has settled.')
    }
}
# The last time a replication was applied to this virtual machine as a replica, or $null when it cannot be read.
function Get-RpLastReplication($Vm) {
    $m = $null
    try { $m = Hyper-V\Measure-VMReplication -VM $Vm -ErrorAction Stop } catch { return $null }
    foreach ($n in @('LastReplicationTime', 'LReplTime')) {
        $v = Get-Prop $m $n
        if ($null -ne $v) {
            $t = ConvertTo-UtcTime $v
            if ($null -ne $t -and $t.Year -gt 2000) { return $t }
        }
    }
    return $null
}
# A replication that arrived after this step began (its startingAt) means the primary still sends: it is live. A best-effort local check, not the
# split-brain guard (that is the server's read of the primary, ADR-0117): it catches a live primary only if its replication cycle fires in this
# window, and only when the time can be read. A primary that is off or prepared sends nothing more, so it never refuses a genuine failover.
function Assert-RpNoLateReplication($Vm, $Step) {
    $startedAt = ConvertTo-UtcTime (Get-Prop $Step 'startingAt')
    if ($null -eq $startedAt) { return }
    $last = Get-RpLastReplication $Vm
    if ($null -ne $last -and $last -gt $startedAt.AddSeconds(5)) {
        Stop-With 'replica_primary_live' 'The primary is still replicating to this host (a replication arrived after the failover began), so it is still live. Failing over now would raise an out-of-date copy. Cancel the preparation on the primary (or shut the primary down) and try again.'
    }
}

# ======================================================================================================================
# kind replica_configure: replica_configure_host. One step, configure: the replication server accepts Kerberos over HTTP (port 80), the
# primary is authorized, Hyper-V's firewall rule for the listener is on. What was there before is in params.before.
# ======================================================================================================================
function Test-Step-replica_configure-configure($E, $Step, $X) {
    $primary = [string](Get-RpParam $E 'primaryServer')
    $srv = Hyper-V\Get-VMReplicationServer
    if ((Get-Prop $srv 'ReplicationEnabled') -ne $true -or [int](Get-Prop $srv 'KerberosAuthenticationPort') -ne 80) { return 'notdone' }
    if (-not (ConvertTo-EnumText (Get-Prop $srv 'AllowedAuthenticationType')).Contains('kerberos')) { return 'notdone' }
    $have = @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue | Where-Object { ([string]$_.AllowedPrimaryServer).Equals($primary, [StringComparison]::OrdinalIgnoreCase) })
    if ($have.Count -eq 0) { return 'notdone' }
    $rule = Get-RpFirewallRule
    if ($null -eq $rule -or -not (Test-RpRuleEnabled $rule)) { return 'notdone' }
    return 'done'
}
function Invoke-Step-replica_configure-configure($E, $Step, $X) {
    $primary = [string](Get-RpParam $E 'primaryServer')
    $storage = [string](Get-RpParam $E 'storagePath')
    if ((Get-PathReason $storage) -ne '') { Stop-With 'path_refused' 'That folder cannot be used.' }
    $rule = Get-RpFirewallRule
    if ($null -eq $rule) { Stop-With 'replica_firewall_missing' 'This computer has no firewall rule for the Hyper-V Replica HTTP listener, so it cannot receive replicas.' }
    $srv = Hyper-V\Get-VMReplicationServer
    if ((Get-Prop $srv 'ReplicationEnabled') -eq $true -and [int](Get-Prop $srv 'KerberosAuthenticationPort') -ne 80) {
        Stop-With 'replica_port_differs' 'Replication is already on with another port. EasyRMM uses port 80; change it in Hyper-V Manager first.'
    }
    # Certificate replication that is set up already stays: the host then accepts both.
    $auth = 'Kerberos'
    if ((ConvertTo-EnumText (Get-Prop $srv 'AllowedAuthenticationType')).Contains('certificate')) { $auth = 'CertificateAndKerberos' }
    Hyper-V\Set-VMReplicationServer -ReplicationEnabled $true -AllowedAuthenticationType $auth -KerberosAuthenticationPort 80 -ErrorAction Stop
    $have = @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue | Where-Object { ([string]$_.AllowedPrimaryServer).Equals($primary, [StringComparison]::OrdinalIgnoreCase) })
    if ($have.Count -eq 0) { Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer $primary -ReplicaStorageLocation $storage -TrustGroup 'EasyRMM' -ErrorAction Stop }
    if (-not (Test-RpRuleEnabled $rule)) { Enable-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction Stop }
    return @{ done = $true }
}
# The cmdlet's name of an authentication read as snake case text.
function ConvertTo-RpAuthentication([string]$Text) {
    if ($Text -eq 'certificate') { return 'Certificate' }
    if ($Text -eq 'certificate_and_kerberos') { return 'CertificateAndKerberos' }
    return 'Kerberos'
}
# Puts back what params.before says was there: an entry this operation made goes, the listener's rule goes off if it was off, and the
# server goes back to its authentication (or off if it was off). Nothing else is touched.
function Undo-replica_undo_configure($E, $Step, $Ids) {
    $b = Get-RpParam $E 'before'
    $primary = [string](Get-RpParam $E 'primaryServer')
    if ((Get-Prop $b 'entryExisted') -ne $true) {
        $have = @(Hyper-V\Get-VMReplicationAuthorizationEntry -ErrorAction SilentlyContinue | Where-Object { ([string]$_.AllowedPrimaryServer).Equals($primary, [StringComparison]::OrdinalIgnoreCase) })
        if ($have.Count -gt 0) { Hyper-V\Remove-VMReplicationAuthorizationEntry -AllowedPrimaryServer $primary -Confirm:$false -ErrorAction Stop }
    }
    $rule = Get-RpFirewallRule
    if ($null -ne $rule -and (Get-Prop $b 'firewallEnabled') -ne $true -and (Test-RpRuleEnabled $rule)) { Disable-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction Stop }
    if ((Get-Prop $b 'enabled') -ne $true) {
        Hyper-V\Set-VMReplicationServer -ReplicationEnabled $false -ErrorAction Stop
    } else {
        Hyper-V\Set-VMReplicationServer -AllowedAuthenticationType (ConvertTo-RpAuthentication ([string](Get-Prop $b 'authentication'))) -ErrorAction Stop
    }
}
function Get-Safe-replica_configure($E, $Step = $null, $X = $null) {
    return (Get-RpSafe 'replica_configure.configure' 'The host accepts replicas only when all of it is set: the server, the authorized primary and the firewall rule. Resume finishes what is missing; Roll back puts back what was there before.')
}

# ======================================================================================================================
# kind replica_unconfigure: replica_unconfigure_host. One step, unconfigure: what params.plan lists goes (the primaries EasyRMM authorized,
# Kerberos, the listener's firewall rule, the replication server itself), the server last, so a server that is off means the step is over.
# What was there at the start is in params.before.
# ======================================================================================================================
# The plan's primaries that are still authorized by EasyRMM. A list that was saved empty reads back as nothing, or as one $null.
function Get-RpPlanned($Plan) { return @(@(Get-Prop $Plan 'remove') | Where-Object { $null -ne $_ }) }
function Get-RpStillThere($Plan) {
    $names = @(Get-RpPlanned $Plan | ForEach-Object { [string]$_.primary })
    return @(@(Get-RpEntryRows) | Where-Object { $_.trustGroup -ceq 'EasyRMM' -and $names -contains $_.primary })
}
function Test-Step-replica_unconfigure-unconfigure($E, $Step, $X) {
    $plan = Get-RpParam $E 'plan'
    if (@(Get-RpStillThere $plan).Count -gt 0) { return 'notdone' }
    $srv = Hyper-V\Get-VMReplicationServer
    if ((Get-Prop $plan 'serverOff') -eq $true -and (Get-Prop $srv 'ReplicationEnabled') -eq $true) { return 'notdone' }
    $auth = [string](Get-Prop $plan 'authentication')
    if ($auth -ne '' -and (ConvertTo-EnumText (Get-Prop $srv 'AllowedAuthenticationType')) -ne $auth) { return 'notdone' }
    $rule = Get-RpFirewallRule
    if ((Get-Prop $plan 'ruleOff') -eq $true -and $null -ne $rule -and (Test-RpRuleEnabled $rule)) { return 'notdone' }
    return 'done'
}
function Invoke-Step-replica_unconfigure-unconfigure($E, $Step, $X) {
    $plan = Get-RpParam $E 'plan'
    # A computer that does not receive is left alone.
    if ((Get-Prop (Hyper-V\Get-VMReplicationServer) 'ReplicationEnabled') -ne $true) { return @{ done = $true } }
    Assert-RpNothingReceives
    $there = @(Get-RpStillThere $plan)
    # Somebody else's server that the operator chose to turn off (plan.notOurs) has primaries of its own: they stay, and do not stop it.
    if ((Get-Prop $plan 'serverOff') -eq $true -and (Get-Prop $plan 'notOurs') -ne $true -and (@(Get-RpEntryRows).Count -gt $there.Count -or (Get-Prop (Hyper-V\Get-VMReplicationServer) 'ReplicationAllowedFromAnyServer') -eq $true)) {
        Stop-With 'replica_state' 'The replication settings of this computer changed since this was asked. Roll back, then try again.'
    }
    foreach ($x in $there) { Hyper-V\Remove-VMReplicationAuthorizationEntry -AllowedPrimaryServer $x.primary -Confirm:$false -ErrorAction Stop }
    $auth = [string](Get-Prop $plan 'authentication')
    if ($auth -ne '') { Hyper-V\Set-VMReplicationServer -AllowedAuthenticationType (ConvertTo-RpAuthentication $auth) -ErrorAction Stop }
    $rule = Get-RpFirewallRule
    if ((Get-Prop $plan 'ruleOff') -eq $true -and $null -ne $rule -and (Test-RpRuleEnabled $rule)) { Disable-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction Stop }
    if ((Get-Prop $plan 'serverOff') -eq $true) { Hyper-V\Set-VMReplicationServer -ReplicationEnabled $false -ErrorAction Stop }
    return @{ done = $true }
}
# The settings that turn the replication server on again as params.before says it was.
function Get-RpServerRestore($Before) {
    $auth = [string](Get-Prop $Before 'authentication')
    $set = @{ ReplicationEnabled = $true; AllowedAuthenticationType = (ConvertTo-RpAuthentication $auth) }
    if ($auth.Contains('kerberos')) { $set['KerberosAuthenticationPort'] = [int](Get-Prop $Before 'port') }
    if ($auth.Contains('certificate')) {
        $set['CertificateAuthenticationPort'] = [int](Get-Prop $Before 'certificatePort')
        $set['CertificateThumbprint'] = [string](Get-Prop $Before 'certificateThumbprint')
    }
    return $set
}
# Puts back what the step took away: the server as params.before says, then the primaries, then the firewall rule.
function Undo-replica_undo_unconfigure($E, $Step, $Ids) {
    $b = Get-RpParam $E 'before'
    $plan = Get-RpParam $E 'plan'
    if ((Get-Prop $b 'enabled') -ne $true) { return }
    if ((Get-Prop $plan 'serverOff') -eq $true -or [string](Get-Prop $plan 'authentication') -ne '') {
        $set = Get-RpServerRestore $b
        Hyper-V\Set-VMReplicationServer @set -ErrorAction Stop
    }
    $have = @(@(Get-RpEntryRows) | ForEach-Object { $_.primary })
    foreach ($x in @(Get-RpPlanned $plan)) {
        if ($have -notcontains [string]$x.primary) { Hyper-V\New-VMReplicationAuthorizationEntry -AllowedPrimaryServer ([string]$x.primary) -ReplicaStorageLocation ([string]$x.storage) -TrustGroup ([string]$x.trustGroup) -ErrorAction Stop }
    }
    $rule = Get-RpFirewallRule
    if ($null -ne $rule -and (Get-Prop $b 'firewallEnabled') -eq $true -and -not (Test-RpRuleEnabled $rule)) { Enable-NetFirewallRule -Name 'VIRT-HVRHTTPL-In-TCP-NoScope' -ErrorAction Stop }
}
function Get-Safe-replica_unconfigure($E, $Step = $null, $X = $null) {
    return (Get-RpSafe 'replica_unconfigure.unconfigure' 'The host may still accept replicas in part. Resume finishes stopping it; Roll back puts back what was there before.')
}

# ======================================================================================================================
# kind replica_enable: replica_enable. Steps enable (replication on, first copy not started) and start_initial (the first copy begins;
# Hyper-V goes on with it by itself, and it survives a restart of either host).
# ======================================================================================================================
function Test-Step-replica_enable-enable($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and $snap.state -ne 'disabled') { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_enable-enable($E, $Step, $X) {
    $id = Get-RpVmId $E
    $snap = Get-RpSnapshot $id
    Assert-RpAllowed 'enable' $snap
    # The VM is written down, and saved, before the effect that makes the replication; it is a registered VM, never a leftover candidate.
    $null = Add-OpOutput $E 'vm' $id 0 $false $null
    $null = Save-OpEntry $E $false
    $spec = @{
        ReplicaServerName = [string](Get-RpParam $E 'replicaServer')
        ReplicaServerPort = 80
        AuthenticationType = 'Kerberos'
        ReplicationFrequencySec = [int](Get-RpParam $E 'frequencySeconds')
        CompressionEnabled = ((Get-RpParam $E 'compression') -eq $true)
    }
    $points = [int](Get-RpParam $E 'recoveryPoints')
    if ($points -gt 0) { $spec['RecoveryHistory'] = $points }
    Hyper-V\Enable-VMReplication -VM $snap.vm @spec -ErrorAction Stop
    return @{ done = $true }
}
function Test-Step-replica_enable-start_initial($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (@('initial_replication_in_progress', 'waiting_for_initial_replication', 'replicating') -contains $snap.state) { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_enable-start_initial($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -ne 'primary') { Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + $snap.mode + '", state "' + $snap.state + '", which does not allow this.') }
    if ($snap.state -eq 'ready_for_initial_replication') {
        Hyper-V\Start-VMInitialReplication -VM $snap.vm -ErrorAction Stop
    } elseif (@('initial_replication_in_progress', 'waiting_for_initial_replication', 'replicating') -notcontains $snap.state) {
        Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + $snap.mode + '", state "' + $snap.state + '", which does not allow this.')
    }
    return @{ done = $true }
}
# Roll back is "turn the replication off again": the replica virtual machine on the other host is left as it is (a registered VM).
function Undo-replica_undo_enable($E, $Step, $Ids) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and $snap.state -ne 'disabled') {
        # Piped by the replication object: Remove-VMReplication -VM <object> throws a NullReference VirtualizationException on a real host.
        $rep = @(Hyper-V\Get-VMReplication -VM $snap.vm -ErrorAction Stop)
        if ($rep.Count -gt 0) { $rep | Hyper-V\Remove-VMReplication -Confirm:$false -ErrorAction Stop }
    }
}
function Get-Safe-replica_enable($E, $Step = $null, $X = $null) {
    if ($null -ne $Step -and [string]$Step.name -eq 'start_initial') {
        return (Get-RpSafe 'replica_enable.start_initial' 'Replication is on and the first copy is being started. Hyper-V does the copy itself. Resume starts it if it did not start; Roll back turns the replication off.')
    }
    return (Get-RpSafe 'replica_enable.enable' 'Nothing is copied yet. Resume turns replication on; Roll back leaves the virtual machine as it was.')
}

# ======================================================================================================================
# kind replica_failover_planned: the primary's half of a planned failover. mode prepare: quiesce (the guest is shut down), send_delta
# (the last changes go to the replica; the VM is then "prepared for failover"). mode cancel: cancel (the preparation is cancelled and
# replication goes on), start (the VM is started again when asked). The replica is switched over by replica_reverse, on the other host,
# and only after this operation has succeeded.
# ======================================================================================================================
function Test-Step-replica_failover_planned-quiesce($E, $Step, $X) {
    if ((Get-RpVmRun (Get-RpVmId $E)) -eq 'off') { return 'done' }
    # A guest that does not shut down in a quarter of an hour is not turned off: the operation is interrupted and a person decides.
    if ((Get-RpMinutesSince (Get-Prop $Step 'startingAt')) -gt 15) { return 'failed' }
    return 'notdone'
}
function Invoke-Step-replica_failover_planned-quiesce($E, $Step, $X) {
    $id = Get-RpVmId $E
    $snap = Get-RpSnapshot $id
    if ((ConvertTo-EnumText $snap.vm.State) -eq 'off') { return @{ skip = $true } }
    Assert-RpAllowed 'failover_prepare' $snap
    Start-RpGuestShutdown $id
    return @{ jobId = ''; done = $false }
}
function Undo-replica_undo_quiesce($E, $Step, $Ids) {
    $id = Get-RpVmId $E
    if ((Get-RpParam $E 'wasRunning') -eq $true -and (Get-RpVmRun $id) -eq 'off') { Start-RpVm $id }
}
function Test-Step-replica_failover_planned-send_delta($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and $snap.state -eq 'prepared_for_failover') { return 'done' }
    if ($snap.state -eq 'error') { return 'failed' }
    return 'notdone'
}
function Invoke-Step-replica_failover_planned-send_delta($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ((ConvertTo-EnumText $snap.vm.State) -ne 'off') { Stop-With 'vm_must_be_off' 'The virtual machine must be off before the last changes are sent.' }
    Assert-RpAllowed 'failover_prepare' $snap
    return @{ work = $true }
}
# Runs in a work task of the runner: the call returns when the last changes have reached the replica.
function Work-replica_failover_planned-send_delta($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and $snap.state -eq 'prepared_for_failover') { return @{ prepared = $true } }
    Assert-RpAllowed 'failover_prepare' $snap
    Hyper-V\Start-VMFailover -VM $snap.vm -Prepare -Confirm:$false -ErrorAction Stop
    return @{ prepared = $true }
}
# The last step of the preparation: the virtual machine (prepared, off, still this host's) is told that the new primary may replicate to it, which is
# what lets the reversal on the other host reach this one (Hyper-V: "does not have the AllowedPrimaryServer property set" otherwise). It runs while
# the failover is only PREPARED, so a failure leaves this host the primary: Roll back cancels the preparation and nothing has been switched over.
# No rollback of its own: the allowed primary on the virtual machine is harmless while it replicates the other way.
function Test-Step-replica_failover_planned-authorize_reverse($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (-not ($snap.mode -eq 'primary' -and $snap.state -eq 'prepared_for_failover')) { return 'notdone' }
    $want = [string](Get-RpParam $E 'reversePrimary')
    $have = [string](Get-Prop (Hyper-V\Get-VMReplication -VM $snap.vm -ErrorAction Stop | Select-Object -First 1) 'AllowedPrimaryServer')
    if ($want -ne '' -and $have -ne '' -and $have.Split('.')[0].Equals($want.Split('.')[0], [StringComparison]::OrdinalIgnoreCase)) { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_failover_planned-authorize_reverse($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    # Only a prepared failover of a primary: anything else is not the state this step was made for.
    if (-not ($snap.mode -eq 'primary' -and $snap.state -eq 'prepared_for_failover')) {
        Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + [string]$snap.mode + '", state "' + [string]$snap.state + '", which does not allow this.')
    }
    $named = [string](Get-RpParam $E 'reversePrimary')
    $now = [string](Get-Prop (Hyper-V\Get-VMReplication -VM $snap.vm -ErrorAction Stop | Select-Object -First 1) 'ReplicaServerName')
    # The other host is the one the preparation named; a replication that points elsewhere now is not authorized for.
    if ($named -eq '' -or -not $now.Split('.')[0].Equals($named.Split('.')[0], [StringComparison]::OrdinalIgnoreCase)) {
        Stop-With 'replica_reverse_not_ready' 'The replica server of this virtual machine is not the one the preparation named, so the reversed replication is not authorized. Roll back and prepare again.'
    }
    $entry = Assert-RpReverseReady $named
    Hyper-V\Set-VMReplication -VM $snap.vm -AllowedPrimaryServer ([string](Get-Prop $entry 'AllowedPrimaryServer')) -ErrorAction Stop
    return @{ done = $true }
}
# Roll back before the switch-over: the preparation is cancelled and replication goes on. (An operation that has succeeded cannot be rolled
# back; mode cancel is the way out of it, and the server refuses it once replica_reverse has started on the other host.)
function Undo-replica_undo_prepare($E, $Step, $Ids) {
    $id = Get-RpVmId $E
    Stop-RpWork $E $Step
    $snap = Get-RpSnapshot $id
    # F4: never dismiss (or act on) a state that is still changing -- a transitional state here could still settle into prepared_for_failover,
    # and a no-op rollback would leave the primary prepared while the record said rolled back.
    Assert-RpSettled $snap
    if ($snap.mode -eq 'primary' -and $snap.state -eq 'prepared_for_failover') { Hyper-V\Stop-VMFailover -VM $snap.vm -Confirm:$false -ErrorAction Stop; return }
    # Any other settled state (the preparation did not take, or was already cancelled): nothing to undo.
}
function Test-Step-replica_failover_planned-cancel($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and $snap.state -eq 'replicating') { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_failover_planned-cancel($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    Assert-RpAllowed 'failover_cancel' $snap
    Hyper-V\Stop-VMFailover -VM $snap.vm -Confirm:$false -ErrorAction Stop
    return @{ done = $true }
}
function Test-Step-replica_failover_planned-start($E, $Step, $X) {
    if ((Get-RpVmRun (Get-RpVmId $E)) -eq 'running') { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_failover_planned-start($E, $Step, $X) {
    $id = Get-RpVmId $E
    if ((Get-RpParam $E 'startAfter') -ne $true -or (Get-RpVmRun $id) -ne 'off') { return @{ skip = $true } }
    Start-RpVm $id
    return @{ jobId = ''; done = $false }
}
function Get-Safe-replica_failover_planned($E, $Step = $null, $X = $null) {
    if ($null -ne $Step -and [string]$Step.name -eq 'send_delta') {
        return (Get-RpSafe 'replica_failover_planned.send_delta' 'The virtual machine is off and its replica is nearly up to date. Nothing has been switched over: the virtual machine is still this host''s. Resume sends the last changes; Roll back cancels the preparation and starts the machine again.')
    }
    if ($null -ne $Step -and [string]$Step.name -eq 'authorize_reverse') {
        return (Get-RpSafe 'replica_failover_planned.authorize_reverse' 'The virtual machine is off and prepared, and its last changes are on the replica. Nothing has been switched over: the virtual machine is still this host''s. Resume lets the other host replicate back to it; Roll back cancels the preparation and starts the machine again.')
    }
    if ($null -ne $Step -and @('cancel', 'start') -contains [string]$Step.name) {
        return (Get-RpSafe 'replica_failover_planned.cancel' 'The failover is being cancelled and nothing has been switched over. Resume carries on cancelling.')
    }
    return (Get-RpSafe 'replica_failover_planned.quiesce' 'The guest is being asked to shut down. Nothing has been sent or switched over. Resume asks again; Roll back starts the machine again if it had been running.')
}

# ======================================================================================================================
# kind replica_reverse: the replica's half of a planned failover, or only the reversal of a replication that has failed over already.
# Steps fail_over (the replica becomes the virtual machine; skipped when switchOver is false), reverse (the old primary becomes the
# replica), start (the virtual machine is started when asked). Before fail_over, Roll back cancels; after reverse, nothing can be undone here.
# ======================================================================================================================
function Test-Step-replica_reverse-fail_over($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (@('failed_over_waiting_completion', 'failed_over') -contains $snap.state) { return 'done' }
    if ($snap.mode -eq 'primary') { return 'done' }
    if ($snap.state -eq 'error') { return 'failed' }
    return 'notdone'
}
function Invoke-Step-replica_reverse-fail_over($E, $Step, $X) {
    if ((Get-RpParam $E 'switchOver') -ne $true) { return @{ skip = $true } }
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    Assert-RpAllowed 'failover_switch' $snap
    return @{ work = $true }
}
# Runs in a work task of the runner. It never starts the virtual machine and never removes the replication.
function Work-replica_reverse-fail_over($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (@('failed_over_waiting_completion', 'failed_over') -contains $snap.state) { return @{ failedOver = $true } }
    Assert-RpAllowed 'failover_switch' $snap
    # In a planned failover the primary is off and prepared, so a replication after this step began means its preparation was cancelled outside
    # EasyRMM: failing over would raise an out-of-date copy beside it.
    Assert-RpNoLateReplication $snap.vm $Step
    Hyper-V\Start-VMFailover -VM $snap.vm -Confirm:$false -ErrorAction Stop
    return @{ failedOver = $true }
}
function Undo-replica_undo_failover($E, $Step, $Ids) {
    $id = Get-RpVmId $E
    # The work task that runs Start-VMFailover is stopped first, and the state is read after it has settled: a rollback never leaves a late
    # failover to finish behind it (that would raise a copy here while the primary is cancelled).
    Stop-RpWork $E $Step
    $snap = Get-RpSnapshot $id
    # F4: refuse on any state that is still changing, rather than reading a transitional state (e.g. recovery_in_progress) as "nothing happened"
    # and doing a no-op rollback while Hyper-V goes on to finish the failover behind it (split brain). The step stays interrupted and is retried.
    Assert-RpSettled $snap
    # A failover that has been completed cannot be taken back here: this host holds the virtual machine, and the way on is to reverse.
    if ($snap.mode -eq 'primary' -or $snap.state -eq 'failed_over') {
        Stop-With 'replica_cannot_undo' 'The failover has been completed on this host, so it cannot be undone from here. Resume the operation to reverse the replication, or run a planned failover back from the other host.'
    }
    # A half failover that is only waiting for completion is cancelled, so this host is a replica again.
    if ($snap.mode -eq 'replica' -and $snap.state -eq 'failed_over_waiting_completion') { Hyper-V\Stop-VMFailover -VM $snap.vm -Confirm:$false -ErrorAction Stop; return }
    # Any other settled replica state (replicating, suspended, ...): the failover did not take effect, so there is nothing to undo.
}
function Test-Step-replica_reverse-reverse($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary') { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_reverse-reverse($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    Assert-RpAllowed 'reverse' $snap
    Hyper-V\Set-VMReplication -VM $snap.vm -Reverse -Confirm:$false -ErrorAction Stop
    return @{ done = $true }
}
# A reversed replication is not undone by this operation: the way back is a planned failover from the other host.
# While the VM's mode is still "replica" the reversal did not happen, so there is nothing to undo and the rollback goes on to the failover (B1:
# a refusal here would strand the primary off and prepared, with the replica host failed over and no way back).
function Undo-replica_undo_reverse($E, $Step, $Ids) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    # F4: a reversal in progress (a state still changing) must not be read as "not reversed yet" and skipped; it stays interrupted and is retried.
    Assert-RpSettled $snap
    if ($snap.mode -eq 'replica') { return }
    Stop-With 'replica_cannot_undo' 'The replication has been reversed. It cannot be undone from here: run a planned failover from the other host to go back.'
}
# After an unplanned failover the old primary's copy was removed, so the reversed replication waits for a first copy (S9: ReadyForInitialReplication);
# after a planned one the old primary has the copy and the replication simply goes on. The step starts the first copy only when Hyper-V waits for it.
function Test-Step-replica_reverse-start_initial($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and @('initial_replication_in_progress', 'waiting_for_initial_replication', 'replicating') -contains $snap.state) { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_reverse-start_initial($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if ($snap.mode -eq 'primary' -and @('initial_replication_in_progress', 'waiting_for_initial_replication', 'replicating') -contains $snap.state) { return @{ skip = $true } }
    if ($snap.mode -ne 'primary' -or $snap.state -ne 'ready_for_initial_replication') {
        Stop-With 'replica_state' ('The replication of this virtual machine is in mode "' + [string]$snap.mode + '", state "' + [string]$snap.state + '", which does not allow this.')
    }
    Hyper-V\Start-VMInitialReplication -VM $snap.vm -ErrorAction Stop
    return @{ done = $true }
}
function Test-Step-replica_reverse-start($E, $Step, $X) {
    if ((Get-RpVmRun (Get-RpVmId $E)) -eq 'running') { return 'done' }
    return 'notdone'
}
function Invoke-Step-replica_reverse-start($E, $Step, $X) {
    $id = Get-RpVmId $E
    if ((Get-RpParam $E 'startVm') -ne $true -or (Get-RpVmRun $id) -ne 'off') { return @{ skip = $true } }
    Start-RpVm $id
    return @{ jobId = ''; done = $false }
}
function Get-Safe-replica_reverse($E, $Step = $null, $X = $null) {
    if ($null -ne $Step -and [string]$Step.name -eq 'fail_over') {
        return (Get-RpSafe 'replica_reverse.fail_over' 'The replica is being made the virtual machine. The primary has not been changed and is still prepared. Resume goes on; Roll back cancels the failover.')
    }
    if ($null -ne $Step -and [string]$Step.name -eq 'reverse') {
        return (Get-RpSafe 'replica_reverse.reverse' 'This host holds the virtual machine now. Resume reverses the replication; it cannot be rolled back.')
    }
    if ($null -ne $Step -and [string]$Step.name -eq 'start_initial') {
        return (Get-RpSafe 'replica_reverse.start_initial' 'This host holds the virtual machine and the replication is reversed. Resume starts the first copy to the old primary; it cannot be rolled back.')
    }
    return (Get-RpSafe 'replica_reverse.start' 'The failover and the reversal are done. Resume starts the virtual machine if it did not start.')
}

# ======================================================================================================================
# kind replica_failover_unplanned: the replica raised while its primary is down (ADR-0115 section 6.2, W3-7b). Steps fail_over (Start-VMFailover,
# to the recovery point chosen or the latest) and start (when asked). The server let it start only on its three gates and the typed acknowledgement;
# here the table, the replica's own primary and a late replication are checked again. Roll back is wave 2's undo of a failover: Hyper-V turns the
# virtual machine off and discards what it wrote. Completing it is a separate action (replica_failover_complete).
# ======================================================================================================================
function Test-Step-replica_failover_unplanned-fail_over($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (@('failed_over_waiting_completion', 'failed_over') -contains $snap.state) { return 'done' }
    if ($snap.state -eq 'error') { return 'failed' }
    return 'notdone'
}
function Invoke-Step-replica_failover_unplanned-fail_over($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    Assert-RpAllowed 'failover_unplanned' $snap
    return @{ work = $true }
}
# Runs in a work task of the runner. It never starts the virtual machine and never removes the replication.
function Work-replica_failover_unplanned-fail_over($E, $Step, $X) {
    $snap = Get-RpSnapshot (Get-RpVmId $E)
    if (@('failed_over_waiting_completion', 'failed_over') -contains $snap.state) { return @{ failedOver = $true } }
    Assert-RpAllowed 'failover_unplanned' $snap
    Assert-RpPrimaryIs $snap.vm ([string](Get-RpParam $E 'primaryServer'))
    # The primary was found down; a replication after this step began says it is not.
    Assert-RpNoLateReplication $snap.vm $Step
    $point = [string](Get-RpParam $E 'recoveryPointId')
    if ($point -ne '') {
        $s = Get-RpRecoveryPoint $snap.vm $point
        Hyper-V\Start-VMFailover -VMRecoverySnapshot $s -Confirm:$false -ErrorAction Stop
    } else {
        Hyper-V\Start-VMFailover -VM $snap.vm -Confirm:$false -ErrorAction Stop
    }
    return @{ failedOver = $true }
}
function Test-Step-replica_failover_unplanned-start($E, $Step, $X) {
    if ((Get-RpVmRun (Get-RpVmId $E)) -eq 'running') { return 'done' }
    # A virtual machine that does not run three minutes after it was started (a TPM this host cannot open, too little memory) is not tried again:
    # the operation is interrupted and a person decides.
    if ((Get-RpMinutesSince (Get-Prop $Step 'startingAt')) -gt 3) { return 'failed' }
    return 'notdone'
}
function Invoke-Step-replica_failover_unplanned-start($E, $Step, $X) {
    $id = Get-RpVmId $E
    if ((Get-RpParam $E 'startVm') -ne $true -or (Get-RpVmRun $id) -ne 'off') { return @{ skip = $true } }
    Start-RpVm $id
    return @{ jobId = ''; done = $false }
}
function Get-Safe-replica_failover_unplanned($E, $Step = $null, $X = $null) {
    if ($null -ne $Step -and [string]$Step.name -eq 'start') {
        return (Get-RpSafe 'replica_failover_unplanned.failed_over' 'The replica is the virtual machine now, from the recovery point that was chosen. Nothing is final: Roll back returns this host to a waiting replica, which turns the virtual machine off and discards what it wrote here. Resume starts it; complete the failover once you have checked it.')
    }
    return (Get-RpSafe 'replica_failover_unplanned.fail_over' 'The replica is being made the virtual machine. The primary is not changed. Resume goes on; Roll back returns this host to a waiting replica.')
}
