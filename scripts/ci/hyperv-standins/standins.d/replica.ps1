# Stand-ins of WP-R (Hyper-V Replica): the replication cmdlets and the replication server, and the one firewall rule of the Kerberos listener.
# Dot-sourced inside the stand-in module (see standins.ps1), so it can use $script:Vms. A virtual machine's replication is three properties
# of the model's VM (ReplicationState, ReplicationMode, ReplicationHealth), which Get-VM hands out as they are; the cmdlets here move them
# the way Hyper-V does, and every call that changes something is written to $script:ReplCalls, so a case can say what was (and was not) called.
$script:ReplCalls = New-Object System.Collections.ArrayList
$script:ReplServer = $null
$script:ReplEntries = New-Object System.Collections.ArrayList
$script:ReplRule = $null
# A case makes one of these fail the way Hyper-V's does.
$script:ReplFail = @{}
# Per virtual machine (by ID): the AllowedPrimaryServer that Set-VMReplication set. Real Hyper-V refuses a reversal that makes a host the receiver of
# a virtual machine's replication unless that host's copy of the VM names the new primary here (0x80070005, VMMS event 29284); the stand-in keeps
# one VM object for both hosts, so it models the old primary's per-VM property and the reversal's need for it with this one table.
$script:ReplAllowed = @{}
# The last time a replication was applied (Measure-VMReplication); a case sets it to show a primary that is, or is not, still replicating.
$script:ReplLast = [datetime]'2026-12-17T10:00:00Z'
# The state a reversal leaves (Set-VMReplication -Reverse). After a planned failover the old primary holds a prepared copy and the reversal
# replicates at once; after an unplanned one the old copy was removed first, and real Hyper-V (spike S9, on two real hosts) leaves the new primary
# ReadyForInitialReplication, so the first copy has to be started.
$script:ReplReverseState = 'Replicating'

function Reset-StandInReplication {
    $script:ReplCalls = New-Object System.Collections.ArrayList
    $script:ReplEntries = New-Object System.Collections.ArrayList
    $script:ReplFail = @{}
    $script:ReplAllowed = @{}
    $script:ReplLast = [datetime]'2026-12-17T10:00:00Z'
    $script:ReplReverseState = 'Replicating'
    $script:ReplServer = [ordered]@{
        ReplicationEnabled = $false; AllowedAuthenticationType = [Microsoft.HyperV.PowerShell.RecoveryAuthenticationType]::Kerberos
        KerberosAuthenticationPort = 80; ReplicationAllowedFromAnyServer = $false
    }
    $script:ReplRule = [pscustomobject]@{ Name = 'VIRT-HVRHTTPL-In-TCP-NoScope'; Enabled = 'False' }
}
Reset-StandInReplication
function Get-StandInReplicationCalls { return @($script:ReplCalls) }
function Reset-StandInReplicationCalls { $script:ReplCalls = New-Object System.Collections.ArrayList }
function Set-StandInReplicationFailure([string]$Cmdlet, [string]$Message) { $script:ReplFail[$Cmdlet] = $Message }
function Set-StandInLastReplication($Time) { $script:ReplLast = [datetime]$Time }
function Set-StandInReverseState([string]$State) { $script:ReplReverseState = $State }
function Set-StandInFirewallRule([bool]$Present, [bool]$Enabled) {
    if ($Present) { $script:ReplRule = [pscustomobject]@{ Name = 'VIRT-HVRHTTPL-In-TCP-NoScope'; Enabled = $(if ($Enabled) { 'True' } else { 'False' }) } } else { $script:ReplRule = $null }
}
# Sets what Get-VM shows of a VM's replication, by the enums' names.
function Set-StandInReplication($VM, [string]$State, [string]$Mode, [string]$Health = 'Normal') {
    $v = @(Get-StandInVmFrom $VM '')[0]
    Add-Member -InputObject $v -NotePropertyName ReplicationState -NotePropertyValue ([Microsoft.HyperV.PowerShell.VMReplicationState]$State) -Force
    Add-Member -InputObject $v -NotePropertyName ReplicationMode -NotePropertyValue ([Microsoft.HyperV.PowerShell.VMReplicationMode]$Mode) -Force
    Add-Member -InputObject $v -NotePropertyName ReplicationHealth -NotePropertyValue ([Microsoft.HyperV.PowerShell.VMReplicationHealthState]$Health) -Force
    $v.ReplicationHealth = [Microsoft.HyperV.PowerShell.VMReplicationHealthState]$Health
}
function Get-ReplProp($Obj, [string]$Name) {
    if ($null -ne $Obj.PSObject.Properties[$Name]) { return $Obj.$Name }
    return $null
}
function Add-ReplCall([string]$Name) {
    $null = $script:ReplCalls.Add($Name)
    if ($script:ReplFail.ContainsKey($Name)) { throw $script:ReplFail[$Name] }
}
function Move-ReplState($VM, [string]$State, [string]$Mode) {
    $v = @(Get-StandInVmFrom $VM '')[0]
    Add-Member -InputObject $v -NotePropertyName ReplicationState -NotePropertyValue ([Microsoft.HyperV.PowerShell.VMReplicationState]$State) -Force
    if ($Mode) { Add-Member -InputObject $v -NotePropertyName ReplicationMode -NotePropertyValue ([Microsoft.HyperV.PowerShell.VMReplicationMode]$Mode) -Force }
}

function Get-VMReplication {
    [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
    process {
        foreach ($v in @(Get-StandInVmFrom $VM '')) {
            New-StandInObject 'VMReplication' ([ordered]@{
                VMId = $v.Id; State = (Get-ReplProp $v 'ReplicationState'); Mode = (Get-ReplProp $v 'ReplicationMode'); Health = (Get-ReplProp $v 'ReplicationHealth')
                ReplicationRelationshipType = [Microsoft.HyperV.PowerShell.VMReplicationRelationshipType]::Simple
                PrimaryServerName = 'standin-primary'; ReplicaServerName = 'standin-replica'; ReplicaServerPort = 80
                AllowedPrimaryServer = [string]$script:ReplAllowed[([string]$v.Id).ToLowerInvariant()]
                AuthenticationType = [Microsoft.HyperV.PowerShell.ReplicationAuthenticationType]::Kerberos; FrequencySec = 300; CompressionEnabled = $true })
        }
    }
}
function Measure-VMReplication {
    [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
    process { New-StandInObject 'VMReplicationStatistics' ([ordered]@{ LastReplicationTime = $script:ReplLast; PendingReplicationSize = [long]0; MissedReplicationCount = 0 }) }
}
function Enable-VMReplication {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$VM, [string]$ReplicaServerName, [int]$ReplicaServerPort, [string]$AuthenticationType, [int]$ReplicationFrequencySec,
        [bool]$CompressionEnabled, [int]$RecoveryHistory)
    process { Add-ReplCall 'Enable-VMReplication'; Move-ReplState $VM 'ReadyForInitialReplication' 'Primary' }
}
function Start-VMInitialReplication {
    [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
    process { Add-ReplCall 'Start-VMInitialReplication'; Move-ReplState $VM 'InitialReplicationInProgress' '' }
}
# A failover to an older recovery point takes the checkpoint (-VMRecoverySnapshot) and no VM; the call is written down as such.
function Start-VMFailover {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VM, $VMRecoverySnapshot, [switch]$AsTest, [switch]$Prepare)
    process {
        if ($null -ne $VMRecoverySnapshot) {
            Add-ReplCall 'Start-VMFailover(-VMRecoverySnapshot)'
            $VM = @(Hyper-V\Get-VM -Id $VMRecoverySnapshot.VMId)[0]
        } else { Add-ReplCall 'Start-VMFailover' }
        if ($Prepare) { Move-ReplState $VM 'PreparedForFailover' '' } elseif (-not $AsTest) { Move-ReplState $VM 'FailedOverWaitingCompletion' '' }
    }
}
function Stop-VMFailover {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VM)
    process { Add-ReplCall 'Stop-VMFailover'; Move-ReplState $VM 'Replicating' '' }
}
# Spike S9: completing a failover leaves FailedOver and removes every recovery point of the VM.
function Complete-VMFailover {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VM)
    process {
        Add-ReplCall 'Complete-VMFailover'
        $v = @(Get-StandInVmFrom $VM '')[0]
        foreach ($s in @($script:Snaps | Where-Object { $_.VMId -eq $v.Id -and @('Replica', 'AppConsistentReplica', 'SyncedReplica') -contains [string](Get-ReplProp $_ 'SnapshotType') })) { $script:Snaps.Remove($s) }
        Move-ReplState $v 'FailedOver' ''
    }
}
function Set-VMReplication {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VM, [switch]$Reverse, [string]$AllowedPrimaryServer)
    process {
        Add-ReplCall 'Set-VMReplication'
        $key = ([string](@(Get-StandInVmFrom $VM '')[0]).Id).ToLowerInvariant()
        if ($PSBoundParameters.ContainsKey('AllowedPrimaryServer')) { $script:ReplAllowed[$key] = $AllowedPrimaryServer }
        if ($Reverse) {
            # The real precondition (found on two real hosts): the old primary must already name the new primary as allowed for this VM.
            if ([string]$script:ReplAllowed[$key] -eq '') { throw 'Failed to reverse replication relationship: Replica Server failed to authorize the connection. Access is denied. (0x80070005)' }
            Move-ReplState $VM $script:ReplReverseState 'Primary'
        }
    }
}
function Remove-VMReplication {
    # Real Hyper-V (found on two real hosts): -VM <object> and a VM piped from Get-VM -Id both throw a NullReference VirtualizationException;
    # what works is the replication object piped from Get-VMReplication (or -VMName, which the by-ID rule forbids here).
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VMReplication, $VM, [string]$VMName)
    process {
        $nre = 'Virtualization exception: Object reference not set to an instance of an object.'
        if ($PSBoundParameters.ContainsKey('VM')) { Add-ReplCall 'Remove-VMReplication(-VM)'; throw $nre }
        if ($PSBoundParameters.ContainsKey('VMName')) { Add-ReplCall 'Remove-VMReplication(-VMName)'; throw 'the by-ID rule: -VMName is not used' }
        if ($null -eq $VMReplication -or $VMReplication.PSObject.TypeNames[0] -notlike '*.VMReplication') { Add-ReplCall 'Remove-VMReplication(piped VM)'; throw $nre }
        Add-ReplCall 'Remove-VMReplication'
        Move-ReplState @(Hyper-V\Get-VM -Id $VMReplication.VMId)[0] 'Disabled' 'None'
    }
}

# Suspend and resume take the piped replication object, as Remove-VMReplication does. Per Microsoft's documentation, not yet seen on a host:
# a resume without -Resynchronize of a replication that waits for one is refused.
function Suspend-VMReplication {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VMReplication)
    process { Add-ReplCall 'Suspend-VMReplication'; Move-ReplState @(Hyper-V\Get-VM -Id $VMReplication.VMId)[0] 'Suspended' '' }
}
function Resume-VMReplication {
    [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]$VMReplication, [switch]$Resynchronize)
    process {
        Add-ReplCall $(if ($Resynchronize) { 'Resume-VMReplication(-Resynchronize)' } else { 'Resume-VMReplication' })
        $v = @(Hyper-V\Get-VM -Id $VMReplication.VMId)[0]
        if (-not $Resynchronize -and [string](Get-ReplProp $v 'ReplicationState') -eq 'ResynchronizeSuspended') { throw 'The replication must be resynchronized.' }
        Move-ReplState $v $(if ($Resynchronize) { 'Resynchronizing' } else { 'Replicating' }) ''
    }
}

function Get-VMReplicationServer {
    [CmdletBinding()] param()
    return (New-StandInObject 'VMReplicationServer' $script:ReplServer)
}
function Set-VMReplicationServer {
    [CmdletBinding()]
    param([bool]$ReplicationEnabled, $AllowedAuthenticationType, [int]$KerberosAuthenticationPort, [bool]$ReplicationAllowedFromAnyServer,
        [int]$CertificateAuthenticationPort, [string]$CertificateThumbprint)
    Add-ReplCall 'Set-VMReplicationServer'
    foreach ($k in @('ReplicationEnabled', 'AllowedAuthenticationType', 'KerberosAuthenticationPort', 'ReplicationAllowedFromAnyServer')) {
        if ($PSBoundParameters.ContainsKey($k)) { $script:ReplServer[$k] = $PSBoundParameters[$k] }
    }
}
function Get-VMReplicationAuthorizationEntry {
    [CmdletBinding()] param()
    foreach ($e in @($script:ReplEntries)) { $e }
}
function New-VMReplicationAuthorizationEntry {
    [CmdletBinding()] param([string]$AllowedPrimaryServer, [string]$ReplicaStorageLocation, [string]$TrustGroup)
    Add-ReplCall 'New-VMReplicationAuthorizationEntry'
    $null = $script:ReplEntries.Add((New-StandInObject 'VMReplicationAuthorizationEntry' ([ordered]@{ AllowedPrimaryServer = $AllowedPrimaryServer; ReplicaStorageLocation = $ReplicaStorageLocation; TrustGroup = $TrustGroup })))
}
function Remove-VMReplicationAuthorizationEntry {
    [CmdletBinding(SupportsShouldProcess)] param([string]$AllowedPrimaryServer)
    Add-ReplCall 'Remove-VMReplicationAuthorizationEntry'
    foreach ($e in @($script:ReplEntries | Where-Object { $_.AllowedPrimaryServer -eq $AllowedPrimaryServer })) { $script:ReplEntries.Remove($e) }
}

# NetSecurity: the one rule of the listener, by its internal name.
function Get-NetFirewallRule {
    [CmdletBinding()] param([string]$Name)
    if ($null -ne $script:ReplRule -and $Name -eq $script:ReplRule.Name) { return $script:ReplRule }
}
function Enable-NetFirewallRule {
    [CmdletBinding()] param([string]$Name)
    Add-ReplCall 'Enable-NetFirewallRule'
    $script:ReplRule.Enabled = 'True'
}
function Disable-NetFirewallRule {
    [CmdletBinding()] param([string]$Name)
    Add-ReplCall 'Disable-NetFirewallRule'
    $script:ReplRule.Enabled = 'False'
}
