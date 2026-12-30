# Cases for the moves of a clustered virtual machine (ADR-0115 section 7, W3-8b): the receive's and the move's steps driven by the runner's
# own state machine, the generated scripts' refusals, the role's start, the cancel of a live move and the rules of a cluster shared volume
# path. The FailoverClusters and ClusterAwareUpdating cmdlets are stand-ins modeled on Microsoft's documented cmdlets and objects
# (Move-ClusterVirtualMachineRole with -Wait 0 and -Cancel, Start-ClusterGroup, ClusterGroup's OwnerNode and State); no runner is a cluster
# node, so every case is a stand-in one, and what a real cluster does is proven in the lab (P2, S12). Dot-sourced by
# scripts/ci/test-hyperv-helpers.ps1. The journal is kept in memory here: what is tested is what the steps and the runner decide.

$ErrorActionPreference = 'Stop'

$script:CmStubs = @('Get-Service', 'Get-Module', 'Get-Cluster', 'Get-ClusterNode', 'Get-ClusterGroup', 'Get-ClusterResource', 'Get-ClusterParameter',
    'Get-CauRun', 'Move-ClusterVirtualMachineRole', 'Start-ClusterGroup', 'Get-ClusterSharedVolume', 'Get-WinEvent', 'Get-SmbServerConfiguration')

# The cluster of one case: two nodes (this computer and NODE2), one virtual machine role owned here.
function New-CmCluster([string]$VmId = '', [string]$State = 'Online') {
    $here = [string][System.Environment]::MachineName
    if ($VmId -eq '') { $VmId = [guid]::NewGuid().ToString() }
    $gid = [guid]::NewGuid().ToString()
    return @{
        here = $here; gid = $gid; vmId = $VmId
        nodes = @([pscustomobject]@{ Name = $here; State = 'Up' }, [pscustomobject]@{ Name = 'NODE2'; State = 'Up' })
        group = [pscustomobject]@{ Name = 'web'; Id = $gid; GroupType = 'VirtualMachine'; State = $State; OwnerNode = [pscustomobject]@{ Name = $here } }
        config = 'Online'; events = @(); startsAs = 'Online'; encrypt = $false
        cau = 'RunNotInProgress'; moves = (New-Object System.Collections.Generic.List[string]); starts = 0; job = $null
    }
}
function Set-CmRole([string]$State, [string]$Owner) {
    $global:CmModel.group.State = $State
    if ($Owner -ne '') { $global:CmModel.group.OwnerNode = [pscustomobject]@{ Name = $Owner } }
}
function Invoke-WithCmCluster([hashtable]$Model, [scriptblock]$Body) {
    $global:CmModel = $Model
    function global:Get-Service { [CmdletBinding()] param($Name) if ($Name -ne 'ClusSvc') { return $null }; return [pscustomobject]@{ Name = 'ClusSvc'; Status = 'Running'; StartType = 'Automatic' } }
    function global:Get-Module { [CmdletBinding()] param([switch]$ListAvailable, $Name) return [pscustomobject]@{ Name = $Name } }
    function global:Get-Cluster { [CmdletBinding()] param() return [pscustomobject]@{ Name = 'CL1'; Id = 'c0000000-0000-4000-8000-000000000001' } }
    function global:Get-ClusterNode { [CmdletBinding()] param() return $global:CmModel.nodes }
    function global:Get-ClusterGroup { [CmdletBinding()] param() return $global:CmModel.group }
    function global:Get-ClusterResource { [CmdletBinding()] param($InputObject) return @(
            [pscustomobject]@{ Name = 'Virtual Machine web'; ResourceType = 'Virtual Machine'; State = $global:CmModel.group.State }
            [pscustomobject]@{ Name = 'Virtual Machine Configuration web'; ResourceType = 'Virtual Machine Configuration'; State = $global:CmModel.config }) }
    function global:Get-WinEvent { [CmdletBinding()] param($FilterHashtable, $MaxEvents) if ($FilterHashtable.LogName -ne 'System') { throw 'No events were found.' }; return $global:CmModel.events }
    function global:Get-SmbServerConfiguration { [CmdletBinding()] param() return [pscustomobject]@{ EncryptData = $global:CmModel.encrypt } }
    function global:Get-ClusterParameter { [CmdletBinding()] param($InputObject, $Name) return [pscustomobject]@{ Name = $Name; Value = $global:CmModel.vmId } }
    function global:Get-CauRun { [CmdletBinding()] param($ClusterName) Write-Warning 'Cannot query WMI object for node NODE2.'; if ($global:CmModel.cau -eq 'error') { throw 'the role is not there' }; return $global:CmModel.cau }
    function global:Move-ClusterVirtualMachineRole {
        [CmdletBinding()] param($InputObject, $Node, $MigrationType, [switch]$Cancel, $Wait)
        if ($Cancel) { $global:CmModel.moves.Add('cancel'); return }
        $global:CmModel.moves.Add("$MigrationType to $Node wait $Wait")
    }
    function global:Start-ClusterGroup { [CmdletBinding()] param($InputObject, $Wait) $global:CmModel.starts++; $InputObject.State = $global:CmModel.startsAs }
    try { & $Body } finally {
        foreach ($f in $script:CmStubs) { Remove-Item -LiteralPath "function:\$f" -ErrorAction SilentlyContinue }
        $global:CmModel = $null
    }
}

# The runner's functions, the steps file and a journal in memory. What it replaces is put back by the Use-HvLib at the end.
function Initialize-CmRunner {
    $null = Use-HvLib 'ops'
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    $null = Import-HvFunctions (Join-Path $repo 'server/internal/winmod/hyperv/ops/runner/_hvrun.ps1')
    Import-Module -Name (Join-Path $repo 'server/internal/winmod/hyperv/cluster/src/steps.psm1') -Global -Force -DisableNameChecking
    $global:CmJournal = @{}
    function global:Lock-OpJournal { return $null }
    function global:Unlock-OpJournal($Mx) { }
    function global:Read-OpEntry([string]$OpId) { return $global:CmJournal[$OpId] }
    function global:Write-OpEntry($E) { $E.revision = [int]$E.revision + 1; $global:CmJournal[[string]$E.opId] = $E; return $E }
    function global:Test-OpSubKey([string]$Sub) { return $false }
    function global:Remove-HostHold([string]$OpId) { }
    function global:Set-HostHoldFields([string]$OpId, $Fields) { }
    function global:Import-StepsFor($E) { return $true }
    # The virtual machine as this host's WMI shows it, and Hyper-V's own migration job (none until a case makes one).
    function global:Get-VmCimNow([string]$VmId) { return [pscustomobject]@{ enabledState = 2 } }
    function global:Find-MigrationJob([string]$VmId, $After) { if ($null -ne $global:CmModel.job) { return 'JOB-1' }; return $null }
    function global:Read-JobInfo([string]$JobId) { return $global:CmModel.job }
}
# A step's refusal as the runner's process raises it (the harness's own Stop-With carries no code through the runner).
function Use-CmRunnerStops { function global:Stop-With($code, $message) { throw ('EASYRMM-STOP:' + [string]$code + ':' + [string]$message) } }
function Remove-CmRunner {
    Remove-Module -Name steps -Force -ErrorAction SilentlyContinue
    $global:CmJournal = $null
    $global:HvClSettled = $null
    $null = Use-HvLib 'hvlib'
}
function New-CmEntry([string]$Kind, [string]$Step, $Params, [bool]$Await = $false) {
    $def = [pscustomobject]@{ name = $Step; title = $Step; await = $Await; atomic = (-not $Await); onFail = 'end' }
    $e = [pscustomobject][ordered]@{
        opId = [guid]::NewGuid().ToString(); kind = $Kind; vmId = $Params.vmId; params = $Params; state = 'running'; direction = 'forward'; revision = 1; epoch = 1
        steps = @((New-OpStepObject 0 $def)); outputs = @(); percent = 0; startedAt = $null; endedAt = $null; ackAt = (Get-NowText); error = $null; safeState = $null
        lastProgressAt = (Get-NowText); runner = $null; stepsSha = 'x'; bootTime = $null
    }
    $global:CmJournal[$e.opId] = $e
    return $e
}
function New-CmMove([string]$Type = 'live', [string]$Want = 'online') {
    $m = $global:CmModel
    return (New-CmEntry 'cluster_move' 'move' ([pscustomobject]@{ groupId = $m.gid; vmId = $m.vmId; node = 'NODE2'; type = $Type; wantState = $Want }))
}
# One runner pass over the entry.
function Step-Cm($E) { Step-OpEntry $E }
function Get-CmStep($E) { return @($E.steps)[0] }
# Time passes: a role seen settled that long ago.
function Set-CmIdle($E, [int]$Seconds) { Set-Prop (Get-CmStep $E) 'idleSince' (ConvertTo-TimeText ([datetime]::UtcNow.AddSeconds(-$Seconds))) }

Case 'a live move: asked without waiting, watched by the role, done when the other node owns it in the state it had' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Step-Cm $e
            $s = Get-CmStep $e
            Check 'the move is asked for without waiting' @($global:CmModel.moves) @('Live to NODE2 wait 0')
            Check 'the job is the cluster''s, keyed by the role' @($s.jobKind, $s.jobId, $s.state) @('cluster', $global:CmModel.gid, 'running')
            Check 'what Cancel needs is kept' @($s.startState, $s.moveType) @(2, 'live')
            Set-CmRole 'Pending' ''
            $global:CmModel.job = [pscustomobject]@{ found = $true; jobState = 4; percent = 40; errorCode = 0; errorDescription = '' }
            Step-Cm $e
            Check 'moving, with Hyper-V''s own percentage' @($e.state, (Get-CmStep $e).percent, (Get-CmStep $e).seenMoving) @('running', 40, $true)
            Set-CmRole 'Online' 'NODE2'
            $global:CmModel.job = $null
            Step-Cm $e
            Step-Cm $e
            Check 'done' @($e.state, (Get-CmStep $e).state) @('succeeded', 'done')
            Check 'never asked twice' $global:CmModel.moves.Count 1
        }
    } finally { Remove-CmRunner }
}

Case 'a quick move that leaves the role offline on the other node fails and says to start it' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove 'quick'
            Step-Cm $e
            Check 'asked as a quick move' @($global:CmModel.moves) @('Quick to NODE2 wait 0')
            Set-CmRole 'Pending' ''
            Step-Cm $e
            Set-CmRole 'Offline' 'NODE2'
            Step-Cm $e
            Check 'not decided at once' $e.state 'running'
            Set-CmIdle $e 60
            Step-Cm $e
            Check 'failed' @($e.state, $e.error.code) @('failed', 'command_failed')
            Check 'where it is' $e.safeState.code 'cluster_move.role_offline'
            Check-True 'the node and the state are named' ($e.error.message -like '*offline on NODE2*Start it*')
        }
    } finally { Remove-CmRunner }
}

Case 'a move that never starts is not called failed before its grace, and then says where the machine is' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Step-Cm $e
            Step-Cm $e
            Set-CmIdle $e 60
            Step-Cm $e
            Check 'still waited for' $e.state 'running'
            Set-CmIdle $e 200
            Step-Cm $e
            Check 'failed, not moved' @($e.state, $e.safeState.code) @('failed', 'cluster_move.not_moved')
        }
    } finally { Remove-CmRunner }
}

Case 'a cluster that does not answer decides nothing' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Step-Cm $e
            function global:Get-ClusterGroup { [CmdletBinding()] param() throw 'the cluster service does not answer' }
            Step-Cm $e
            Check 'still running' $e.state 'running'
        }
    } finally { Remove-CmRunner }
}

Case 'a live move is canceled by the cluster''s own cancel, and ends canceled when the role stays here' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Step-Cm $e
            Set-CmRole 'Pending' ''
            Step-Cm $e
            $r = Invoke-ClusterMoveCancel $global:CmModel.gid $e.opId 1
            Check 'asked' @($r.outcome, $global:CmModel.moves[1]) @('pending', 'cancel')
            Check 'written down before the cluster is asked' (Get-CmStep $e).cancelAsked $true
            Set-CmRole 'Online' ''
            Step-Cm $e
            Set-CmIdle $e 60
            Step-Cm $e
            Check 'canceled' @($e.state, $e.error.code) @('canceled', 'canceled')
        }
    } finally { Remove-CmRunner }
}

Case 'a quick move is not canceled, and a move that handed the role over cannot be' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $q = New-CmMove 'quick'
            Step-Cm $q
            Check 'quick' (Get-Stop { Invoke-ClusterMoveCancel $global:CmModel.gid $q.opId 1 }).code 'not_cancellable'
            $l = New-CmMove
            Step-Cm $l
            Set-CmRole 'Pending' 'NODE2'
            Check 'handed over' (Get-Stop { Invoke-ClusterMoveCancel $global:CmModel.gid $l.opId 1 }).code 'job_finished'
            Check 'no cancel reached the cluster' @($global:CmModel.moves | Where-Object { $_ -eq 'cancel' }).Count 0
        }
    } finally { Remove-CmRunner }
}

Case 'no move starts while Cluster-Aware Updating runs, or cannot be asked' 'standin' {
    Initialize-CmRunner
    Use-CmRunnerStops
    try {
        foreach ($cau in @([pscustomobject]@{ RunId = [guid]::NewGuid() }, 'error')) {
            $m = New-CmCluster
            $m.cau = $cau
            Invoke-WithCmCluster $m {
                $e = New-CmMove
                Step-Cm $e
                Check 'refused' @($e.state, $e.error.code) @('failed', 'cau_running')
                Check 'nothing was asked of the cluster' $global:CmModel.moves.Count 0
            }
        }
    } finally { Remove-CmRunner }
}

Case 'a resumed move attaches to a move still under way, and never starts a second one' 'standin' {
    Initialize-CmRunner
    Use-CmRunnerStops
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Set-Prop (Get-CmStep $e) 'attempt' 2
            Set-Prop (Get-CmStep $e) 'startingAt' (Get-NowText)
            Set-CmRole 'Pending' ''
            Step-Cm $e
            Check 'attached to the cluster''s move' @((Get-CmStep $e).jobKind, (Get-CmStep $e).state, $global:CmModel.moves.Count) @('cluster', 'running', 0)
            $f = New-CmMove
            Set-Prop (Get-CmStep $f) 'attempt' 2
            Set-CmRole 'Online' ''
            Step-Cm $f
            Check 'nothing to attach to' @($f.state, $f.error.code, $global:CmModel.moves.Count) @('failed', 'move_not_resumable', 0)
        }
    } finally { Remove-CmRunner }
}

Case 'the receive records this node''s switches, waits, and is done when it owns the role; a role left offline here counts after its settle time' 'standin' {
    Hyper-V\Reset-StandIn
    Initialize-CmRunner
    try {
        $null = Hyper-V\New-VMSwitch -Name 'LAN' -SwitchType Internal
        $m = New-CmCluster
        $m.group.OwnerNode = [pscustomobject]@{ Name = 'NODE2' }
        Invoke-WithCmCluster $m {
            $e = New-CmEntry 'cluster_receive' 'await' ([pscustomobject]@{ groupId = $global:CmModel.gid; vmId = $global:CmModel.vmId; wantState = 'online' }) $true
            Step-Cm $e
            Check 'the switches are written down' @($e.outputs | Where-Object { $_.kind -eq 'switch' } | ForEach-Object { $_.value }) @('LAN')
            Step-Cm $e
            Check 'waits while the other node owns it' (Get-CmStep $e).state 'running'
            Set-CmRole 'Pending' $global:CmModel.here
            Step-Cm $e
            Check 'a role on its way has not arrived' (Get-CmStep $e).state 'running'
            Set-CmRole 'Failed' $global:CmModel.here
            Step-Cm $e
            Check 'failed here is not at once arrived' (Get-CmStep $e).state 'running'
            $global:HvClSettled[[string]$e.opId] = [datetime]::UtcNow.AddSeconds(-200)
            Step-Cm $e
            Step-Cm $e
            Check 'arrived: it is for Start, not for waiting' $e.state 'succeeded'
        }
    } finally { Remove-CmRunner; Hyper-V\Reset-StandIn }
}

Case 'cluster_vm_move and cluster_vm_receive refuse before anything is written' 'standin' {
    Hyper-V\Reset-StandIn
    $dir = New-HvFolder 'cm'
    try {
        $sw = 'LAN'
        $null = Hyper-V\New-VMSwitch -Name $sw -SwitchType Internal
        $vm = Hyper-V\New-VM -Name (New-HvName 'cm') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir -SwitchName $sw
        $vm.IsClustered = $true
        $null = Hyper-V\Start-VM -VM $vm
        $id = ([string]$vm.Id).ToLowerInvariant()
        $m = New-CmCluster $id
        $ask = {
            param($Extra)
            $p = @{ vmId = $id; vmName = $vm.Name; groupId = $global:CmModel.gid; type = 'live'; opId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString()
                _node = 'NODE2'; _receive = @{ switches = @($sw) } }
            foreach ($k in @($Extra.Keys)) { $p[$k] = $Extra[$k] }
            return (Get-HvCode (Invoke-HvScript 'cluster' 'cluster_vm_move' $p))
        }
        Invoke-WithCmCluster $m {
            Check 'a role another node owns' $(Set-CmRole 'Online' 'NODE2'; & $ask @{}) 'role_not_here'
            Set-CmRole 'Online' $global:CmModel.here
            Check 'a role that does not hold the machine' (& $ask @{ vmId = [guid]::NewGuid().ToString() }) 'role_not_here'
            $global:CmModel.nodes[1].State = 'Paused'
            Check 'a paused node' (& $ask @{}) 'node_not_up'
            $global:CmModel.nodes[1].State = 'Up'
            Check 'a node the cluster does not have' (& $ask @{ _node = 'NODE9' }) 'node_not_up'
            $global:CmModel.cau = [pscustomobject]@{ RunId = [guid]::NewGuid() }
            Check 'an updating run' (& $ask @{}) 'cau_running'
            $global:CmModel.cau = 'error'
            Check 'an updating run that cannot be asked about' (& $ask @{}) 'cau_unknown'
            $global:CmModel.cau = 'RunNotInProgress'
            Check 'a switch the other node lacks' (& $ask @{ _receive = @{ switches = @('other') } }) 'switch_missing'
            Set-CmRole 'Offline' ''
            Check 'a live move of an offline role' (& $ask @{}) 'vm_state'
            Check 'the move was never asked of the cluster' $global:CmModel.moves.Count 0

            $recv = @{ vmId = $id; vmName = $vm.Name; groupId = $global:CmModel.gid; type = 'live'; opId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString() }
            Set-CmRole 'Online' ''
            Check 'a receive on the owner node' (Get-HvCode (Invoke-HvScript 'cluster' 'cluster_vm_receive' $recv)) 'vm_here'
            Set-CmRole 'Failed' 'NODE2'
            Check 'a failed role is started first' (Get-HvCode (Invoke-HvScript 'cluster' 'cluster_vm_receive' $recv)) 'vm_state'
        }
    } finally { Hyper-V\Reset-StandIn }
}

Case 'cluster_role_start brings an offline role online by its group ID, and leaves an online one alone' 'standin' {
    Invoke-WithCmCluster (New-CmCluster '' 'Offline') {
        $p = @{ groupId = $global:CmModel.gid; vmId = $global:CmModel.vmId }
        $r = Invoke-HvScript 'cluster' 'cluster_role_start' $p
        Check 'started' @($r.ok, $r.data.state, $global:CmModel.starts) @($true, 'online', 1)
        $r = Invoke-HvScript 'cluster' 'cluster_role_start' $p
        Check 'not twice' @($r.ok, $global:CmModel.starts) @($true, 1)
        Set-CmRole 'Pending' ''
        Check 'a role the cluster works on' (Get-HvCode (Invoke-HvScript 'cluster' 'cluster_role_start' $p)) 'vm_busy'
    }
}

# A failover cluster's event, as Get-WinEvent gives it.
function New-CmEvent([int]$Id, [string]$Message) { return [pscustomobject]@{ Id = $Id; Message = $Message; TimeCreated = [datetime]::Now } }

Case 'a start the cluster accepts and fails is a failure that carries what it logged' 'standin' {
    Invoke-WithCmCluster (New-CmCluster '' 'Offline') {
        $global:CmModel.startsAs = 'Failed'
        $global:CmModel.events = @((New-CmEvent 1205 "The Cluster service failed to bring clustered role 'web' completely online."),
            (New-CmEvent 21502 "'Virtual Machine web' failed to start.  Not enough memory."), (New-CmEvent 21502 "'Virtual Machine other' failed to start."))
        $p = @{ groupId = $global:CmModel.gid; vmId = $global:CmModel.vmId }
        $r = Invoke-HvScript 'cluster' 'cluster_role_start' $p
        Check 'failed, with its own code' @($r.ok, (Get-HvCode $r)) @($false, 'role_start_failed')
        Check-True 'the state and the logged reason' ($r.error.message -like "*failed on*'Virtual Machine web' failed to start. Not enough memory.*")
        $global:CmModel.group.State = 'Offline'
        $global:CmModel.startsAs = 'PartialOnline'
        $global:CmModel.events = @()
        $r = Invoke-HvScript 'cluster' 'cluster_role_start' $p
        Check 'partly online is not started' (Get-HvCode $r) 'role_start_failed'
        Check-True 'where to look' ($r.error.message -like '*event log*')
    }
}

Case 'a move the cluster refused is called failed with its reason before the long grace' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Step-Cm $e
            $global:CmModel.events = @((New-CmEvent 21502 "'Virtual Machine web' failed to live migrate because a virtual switch used by the VM is disconnected on the destination node 'NODE2'."))
            Step-Cm $e
            Set-CmIdle $e 60
            Step-Cm $e
            Check 'failed after the short grace' @($e.state, $e.safeState.code) @('failed', 'cluster_move.not_moved')
            Check-True 'the logged reason' ($e.error.message -like '*disconnected on the destination node*')
        }
    } finally { Remove-CmRunner }
}

Case 'a move is not done while Hyper-V''s migration job is still going' 'standin' {
    Initialize-CmRunner
    try {
        Invoke-WithCmCluster (New-CmCluster) {
            $e = New-CmMove
            Set-Prop (Get-CmStep $e) 'startingAt' (Get-NowText)
            Set-CmRole 'Online' 'NODE2'
            $global:CmModel.job = [pscustomobject]@{ found = $true; jobState = 4; percent = 97; errorCode = 0; errorDescription = '' }
            Check 'the job still runs' (Test-Step-cluster_move-move $e (Get-CmStep $e) $null) 'running'
            $global:CmModel.job = $null
            Check 'done once it has finished' (Test-Step-cluster_move-move $e (Get-CmStep $e) $null) 'done'
        }
    } finally { Remove-CmRunner }
}

Case 'a stopped role, a protected network, an unencrypted move and a drain are refused before anything is written' 'standin' {
    Hyper-V\Reset-StandIn
    $dir = New-HvFolder 'cmp'
    try {
        $sw = 'LAN'
        $null = Hyper-V\New-VMSwitch -Name $sw -SwitchType Internal
        $vm = Hyper-V\New-VM -Name (New-HvName 'cmp') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir -SwitchName $sw
        $vm.IsClustered = $true
        $null = Hyper-V\Start-VM -VM $vm
        @(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0] | Add-Member -NotePropertyName ClusterMonitored -NotePropertyValue $true -Force
        $id = ([string]$vm.Id).ToLowerInvariant()
        Invoke-WithCmCluster (New-CmCluster $id) {
            $ask = {
                param($Extra)
                $p = @{ vmId = $id; vmName = $vm.Name; groupId = $global:CmModel.gid; type = 'live'; opId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString()
                    _node = 'NODE2'; _receive = @{ switches = @($sw); externalSwitches = @() } }
                foreach ($k in @($Extra.Keys)) { $p[$k] = $Extra[$k] }
                return (Invoke-HvScript 'cluster' 'cluster_vm_move' $p)
            }
            $r = & $ask @{}
            Check 'a protected network on a switch that is not external there' (Get-HvCode $r) 'protected_network'
            Check-True 'the adapter and the switch are named' ($r.error.message -like '*"Network Adapter"*"LAN"*')
            $r = & $ask @{ _requireEncryption = $true }
            Check 'unencrypted: neither node is set up' (Get-HvCode $r) 'unencrypted_migration_refused'
            Check 'unencrypted: a quick move is never shown to be encrypted' (Get-HvCode (& $ask @{ _requireEncryption = $true; type = 'quick' })) 'unencrypted_migration_refused'
            $global:CmModel.nodes[1] | Add-Member -NotePropertyName DrainStatus -NotePropertyValue 'InProgress' -Force
            Check 'a node is being drained' (Get-HvCode (& $ask @{})) 'node_draining'
            $global:CmModel.nodes[1].DrainStatus = 'Completed'
            Set-CmRole 'Offline' ''
            $global:CmModel.config = 'Offline'
            Check 'a role stopped as a whole, on the move' (Get-HvCode (& $ask @{ type = 'quick' })) 'role_stopped'
            $recv = @{ vmId = $id; vmName = $vm.Name; groupId = $global:CmModel.gid; type = 'quick'; opId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString() }
            Set-CmRole 'Offline' 'NODE2'
            Check 'a role stopped as a whole, on the receive' (Get-HvCode (Invoke-HvScript 'cluster' 'cluster_vm_receive' $recv)) 'role_stopped'
            Check 'the move was never asked of the cluster' $global:CmModel.moves.Count 0
        }
    } finally { Hyper-V\Reset-StandIn }
}

Case 'a folder on a cluster shared volume: below a listed, online volume, never the volume itself or another disk' 'standin' {
    $null = Import-HvFunctions (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'server/internal/winmod/hyperv/cluster/scripts/cluster_vm_move_storage.ps1')
    $root = Join-Path ([System.IO.Path]::GetPathRoot([Environment]::SystemDirectory)) 'ClusterStorage'
    $volume = Join-Path $root 'Volume1'
    $global:CmVolume = [pscustomobject]@{ State = 'Online'; SharedVolumeInfo = @([pscustomobject]@{ FriendlyVolumeName = $volume; Partition = [pscustomobject]@{ Size = [long]500GB; FreeSpace = [long]200GB } }) }
    function global:Get-ClusterSharedVolume { [CmdletBinding()] param() return $global:CmVolume }
    try {
        $v = Test-CsvPath (Join-Path $volume 'web')
        Check 'the volume and its space' @($v.path, $v.size, $v.free) @($volume, [long]500GB, [long]200GB)
        Check 'the volume itself' (Get-Stop { Test-CsvPath $volume }).code 'csv_path_refused'
        Check 'a volume the cluster does not list' (Get-Stop { Test-CsvPath (Join-Path (Join-Path $root 'Volume9') 'web') }).code 'csv_path_refused'
        Check 'another disk' (Get-Stop { Test-CsvPath (Join-Path $script:HvWork 'web') }).code 'csv_path_refused'
        $global:CmVolume.State = 'Offline'
        Check 'an offline volume' (Get-Stop { Test-CsvPath (Join-Path $volume 'web') }).code 'csv_path_refused'
        $global:CmVolume.State = 'Online'
        Check 'no room left' (Get-Stop { Assert-CsvSpace $v ([long]190GB) $null }).code 'insufficient_space'
        Check 'room' (Get-Stop { Assert-CsvSpace $v ([long]1GB) $null }) $null
    } finally {
        Remove-Item -LiteralPath 'function:\Get-ClusterSharedVolume' -ErrorAction SilentlyContinue
        $global:CmVolume = $null
        $null = Use-HvLib 'hvlib'
    }
}

# Hyper-V's storage move leaves the folder it emptied behind, with an empty "Virtual Machines" folder in it: a move back must take it.
Case 'a storage move takes a folder that holds empty folders only, and no folder that holds a file' 'standin' {
    $null = Import-HvFunctions (Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'server/internal/winmod/hyperv/cluster/scripts/cluster_vm_move_storage.ps1')
    try {
        $dir = New-HvFolder 'moved-from'
        Check 'an empty folder' (Test-TxNoFiles $dir 0) $true
        $inner = Join-Path (Join-Path $dir 'Virtual Machines') 'x'
        $null = New-Item -ItemType Directory -Force -Path $inner
        Check 'empty folders, however deep' (Test-TxNoFiles $dir 0) $true
        [IO.File]::WriteAllText((Join-Path $inner 'a.vmcx'), 'x')
        Check 'a file anywhere below' (Test-TxNoFiles $dir 0) $false
        Check-True 'nothing was removed' (Test-Path -LiteralPath $inner)
        Check 'a folder that cannot be read' (Test-TxNoFiles (Join-Path $dir 'not-there') 0) $false
    } finally { $null = Use-HvLib 'hvlib' }
}

# The stand-in's virtual machine as a running cluster role owned here, and a Hyper-V whose state change (RequestStateChange) takes effect
# at once, the role going offline with it as the cluster's resource monitor makes it.
function Invoke-WithCmStop([scriptblock]$Stops) {
    Hyper-V\Reset-StandIn
    $dir = New-HvFolder 'cmstop'
    $keep = (Get-Item -LiteralPath function:\Invoke-CimMethod).ScriptBlock
    try {
        $vm = Hyper-V\New-VM -Name (New-HvName 'cmstop') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
        $vm.IsClustered = $true
        $null = Hyper-V\Start-VM -VM $vm
        $global:CmVm = $vm
        $global:CmAsked = New-Object System.Collections.Generic.List[int]
        Invoke-WithCmCluster (New-CmCluster ([string]$vm.Id).ToLowerInvariant()) {
            function global:Invoke-CimMethod {
                [CmdletBinding()] param($InputObject, $MethodName, $Arguments)
                if ($MethodName -ne 'RequestStateChange') { throw ('unexpected method ' + $MethodName) }
                $global:CmAsked.Add([int]$Arguments.RequestedState)
                $global:CmVm.State = $(if ([int]$Arguments.RequestedState -eq 6) { 'Saved' } else { 'Off' })
                $global:CmModel.group.State = 'Offline'
                return [pscustomobject]@{ ReturnValue = [uint32]0 }
            }
            & $Stops @{ vmId = $global:CmModel.vmId; groupId = $global:CmModel.gid; vmName = $global:CmVm.Name }
        }
    } finally {
        Set-Item -LiteralPath function:global:Invoke-CimMethod -Value $keep
        $global:CmVm = $null; $global:CmAsked = $null
        Hyper-V\Reset-StandIn
    }
}

Case 'a clustered role is stopped by saving or turning off its machine, and the answer says where the role is' 'standin' {
    foreach ($way in @(@('cluster_role_stop', @{ how = 'save' }, 6, 'saved'), @('cluster_role_turn_off', @{}, 3, 'off'))) {
        Invoke-WithCmStop {
            param($p)
            foreach ($k in @($way[1].Keys)) { $p[$k] = $way[1][$k] }
            $r = Invoke-HvScript 'cluster' $way[0] $p
            Check ($way[0] + ' stopped') @($r.ok, $r.data.done, $r.data.state, $r.data.vmState, $r.data.ownerNode) @($true, $true, 'offline', $way[3], $global:CmModel.here)
            Check 'Hyper-V was asked once' @($global:CmAsked) @($way[2])
            Check 'a stopped role' (Get-HvCode (Invoke-HvScript 'cluster' $way[0] $p)) 'role_offline'
        }
    }
}

Case 'a role is not stopped mid-move, on another node, in an updating run, or for another machine' 'standin' {
    Invoke-WithCmStop {
        param($p)
        $p.how = 'shutdown'
        $ask = { Get-HvCode (Invoke-HvScript 'cluster' 'cluster_role_stop' $p) }
        Set-CmRole 'Pending' 'NODE2'
        Check 'mid-move, even once it names the target as owner' (& $ask) 'role_moving'
        Set-CmRole 'Online' 'NODE2'
        Check 'another node owns it' (& $ask) 'role_not_here'
        Set-CmRole 'Online' $global:CmModel.here
        $global:CmModel.cau = [pscustomobject]@{ RunId = [guid]::NewGuid() }
        Check 'an updating run' (& $ask) 'cau_running'
        $global:CmModel.cau = 'RunNotInProgress'
        Check 'a guest that cannot be asked' (& $ask) 'no_integration'
        $p.how = 'turn_off'
        Check 'turning off is its own action' (& $ask) 'invalid_params'
        $p.how = 'save'
        $p.vmId = [guid]::NewGuid().ToString()
        Check 'a role that does not hold the machine' (& $ask) 'role_not_here'
        Check 'Hyper-V was never asked' $global:CmAsked.Count 0
    }
}

Case 'a clustered machine''s switch changes only to the name the server checked, the cluster''s copy is refreshed, and a refresh that fails puts the old switch back' 'standin' {
    Hyper-V\Reset-StandIn
    $dir = New-HvFolder 'cmnic'
    try {
        $old = Hyper-V\New-VMSwitch -Name 'old' -SwitchType Internal
        $new = Hyper-V\New-VMSwitch -Name 'new' -SwitchType Internal
        $vm = Hyper-V\New-VM -Name (New-HvName 'cmnic') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir -SwitchName 'old'
        $vm.IsClustered = $true
        Hyper-V\Connect-VMNetworkAdapter -VMNetworkAdapter @(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0] -VMSwitch $old
        $nic = ([string](@(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].Id)).Split('\')[-1]
        $global:CmRefresh = 0
        $global:CmRefreshFails = $false
        Invoke-WithCmCluster (New-CmCluster ([string]$vm.Id).ToLowerInvariant()) {
            function global:Update-ClusterVirtualMachineConfiguration {
                [CmdletBinding()] param($VMId)
                $global:CmRefresh++
                if ($global:CmRefreshFails -and $global:CmRefresh -eq 1) { throw 'the path cannot be checked' }
            }
            $p = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; adapterId = $nic; switchId = ([string]$new.Id) }
            $now = { @(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].SwitchName }
            Check 'not checked by the server' (Get-HvCode (Invoke-HvScript 'network' 'vm_nic_set' $p)) 'cluster_switch_unchecked'
            $p._clusterSwitch = 'new'
            Set-CmRole 'Online' 'NODE2'
            Check 'another node owns the role' (Get-HvCode (Invoke-HvScript 'network' 'vm_nic_set' $p)) 'role_not_here'
            Set-CmRole 'Pending' ''
            Check 'mid-move' (Get-HvCode (Invoke-HvScript 'network' 'vm_nic_set' $p)) 'role_moving'
            Set-CmRole 'Online' $global:CmModel.here
            Check 'nothing changed' @((& $now), $global:CmRefresh) @('old', 0)
            $global:CmRefreshFails = $true
            $r = Invoke-HvScript 'network' 'vm_nic_set' $p
            Check 'a refresh that fails' (Get-HvCode $r) 'cluster_refresh_failed'
            Check 'the old switch is back, and refreshed' @((& $now), $global:CmRefresh) @('old', 2)
            $global:CmRefreshFails = $false
            $global:CmRefresh = 0
            $r = Invoke-HvScript 'network' 'vm_nic_set' $p
            Check 'changed and refreshed' @($r.ok, $r.data.clusterRefreshed, (& $now), $global:CmRefresh) @($true, $true, 'new', 1)
            Check-True 'the audit says so' ($r.data.new -like '*"clusterConfiguration":"refreshed"*')
        }
    } finally {
        Remove-Item -LiteralPath function:\Update-ClusterVirtualMachineConfiguration -ErrorAction SilentlyContinue
        $global:CmRefresh = $null; $global:CmRefreshFails = $null
        Hyper-V\Reset-StandIn
    }
}
