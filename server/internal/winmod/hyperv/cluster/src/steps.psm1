# W3-8b: the steps of a move of a clustered virtual machine between two nodes (ADR-0115 sections 1.2 and 7): kind cluster_receive (await) on the
# target node and kind cluster_move (move) on the owner node. The runner imports this file by its SHA-256 and calls Invoke-Step-<kind>-<step>,
# Test-Step-..., Find-Step-..., Read-Job-..., Get-Progress-... and Get-Safe-<kind>. It runs as SYSTEM in the runner, which has no $p.

# ==== cluster (W3-8b): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument. The
# FailoverClusters cmdlets are used as Microsoft documents them; what was not seen on a real cluster is listed in ADR-0115 (W3-8b) for S12.
# This node's name, as the cluster names its nodes (a seam: the harness models two nodes on one computer).
function Get-ClNodeName { return [string][System.Environment]::MachineName }
function Test-ClSameNode([string]$A, [string]$B) { return ($A -ne '' -and $A.Equals($B, [StringComparison]::OrdinalIgnoreCase)) }
# A virtual machine's clustered role by its group ID, or $null. The list is read whole and compared, so a role is never found by a name.
function Get-ClRole([string]$GroupId) {
    $want = ConvertTo-PlainGuid $GroupId
    if ($want -eq '') { return $null }
    foreach ($g in @(Get-ClusterGroup -ErrorAction Stop)) {
        if ((ConvertTo-PlainGuid ([string]$g.Id)) -eq $want -and [string]$g.GroupType -eq 'VirtualMachine') { return $g }
    }
    return $null
}
# The ID of the virtual machine a role holds (its Virtual Machine resource's VmID), or ''.
function Get-ClRoleVmId($Group) {
    foreach ($r in @(Get-ClusterResource -InputObject $Group -ErrorAction Stop | Where-Object { [string]$_.ResourceType -eq 'Virtual Machine' })) {
        try { return (ConvertTo-PlainGuid ([string](Get-ClusterParameter -InputObject $r -Name VmID -ErrorAction Stop).Value)) } catch { return '' }
    }
    return ''
}
function Get-ClOwner($Group) { return [string]$Group.OwnerNode.Name }
function Get-ClState($Group) { return (ConvertTo-EnumText $Group.State) }
# Where a role is and in what state, or $null when the cluster does not list it: {owner, state}.
function Get-ClWhere([string]$GroupId) {
    $g = Get-ClRole $GroupId
    if ($null -eq $g) { return $null }
    return [pscustomobject]@{ owner = (Get-ClOwner $g); state = (Get-ClState $g) }
}
# Whether a Cluster-Aware Updating run is in progress: $true, $false, or $null when this node cannot say. No answer is never "no".
function Get-ClCauRunning([string]$ClusterName) {
    try {
        $run = Get-CauRun -ClusterName $ClusterName -ErrorAction Stop
        if ($null -eq $run -or [string]$run -match 'RunNotInProgress|NotRunning') { return $false }
        if ($null -ne (Get-Prop $run 'RunId')) { return $true }
    } catch { return $null }
    return $null
}
# ==== end of the shared block ====

function Get-ClParam($E, [string]$Name) {
    $v = Get-Prop $E.params $Name
    if ($null -eq $v) { return '' }
    return [string]$v
}

# ======================================================================================================================
# kind cluster_receive, on the target node. It changes nothing: it records the switches this node has and waits, holding restarts.
# ======================================================================================================================
function Invoke-Step-cluster_receive-await($E, $Step, $X) {
    if (@($E.outputs | Where-Object { [string]$_.kind -eq 'switch' }).Count -eq 0) {
        foreach ($n in @(Hyper-V\Get-VMSwitch -ErrorAction Stop)) { $null = Add-OpOutput $E 'switch' ([string]$n.Name) ([int]$Step.index) $false $null }
        $null = Save-OpEntry $E $false
    }
    return @{}
}
# Done when this node owns the role and it is in the state it had. A role that is here but stays offline or failed for two minutes has arrived
# too: it is for Start, not for waiting. A state on the way (pending) is never "arrived".
function Test-Step-cluster_receive-await($E, $Step, $X) {
    $at = Get-ClWhere (Get-ClParam $E 'groupId')
    $key = [string]$E.opId
    # The runner loads this file again every pass, so the time the role was first seen settled here is kept in the process, not the module.
    if ($null -eq (Get-Variable -Name HvClSettled -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { $global:HvClSettled = @{} }
    $here = ($null -ne $at -and (Test-ClSameNode $at.owner (Get-ClNodeName)))
    if ($here -and $at.state -eq (Get-ClParam $E 'wantState')) { return 'done' }
    if (-not $here -or ($at.state -ne 'offline' -and $at.state -ne 'failed')) { $global:HvClSettled.Remove($key); return 'notdone' }
    if (-not $global:HvClSettled.ContainsKey($key)) { $global:HvClSettled[$key] = [datetime]::UtcNow }
    if (([datetime]::UtcNow - $global:HvClSettled[$key]).TotalSeconds -ge (Get-ClSettleSeconds)) { return 'done' }
    return 'notdone'
}
function Get-ClSettleSeconds { return 120 }
function Get-Progress-cluster_receive-await($E, $Step, $X) {
    $at = Get-ClWhere (Get-ClParam $E 'groupId')
    return @{ bytes = [long]0; total = [long]0; alive = ($null -ne $at -and $at.state -eq 'pending') }
}
function Get-Safe-cluster_receive($E, $Step = $null, $X = $null) {
    return [pscustomobject]@{ code = 'cluster_receive.await'; text = 'This node waits for the virtual machine and holds restarts. Nothing here was changed: the cluster moves the role, and until it does the virtual machine stays on the other node.' }
}

# ======================================================================================================================
# kind cluster_move, on the owner node. One step, move: the cluster's move, started without waiting and watched as the step's job. The
# job's ID is the role's group ID. A Resume never starts a second move.
# ======================================================================================================================
function Get-ClArrived($E) {
    $at = Get-ClWhere (Get-ClParam $E 'groupId')
    return ($null -ne $at -and (Test-ClSameNode $at.owner (Get-ClParam $E 'node')) -and $at.state -eq (Get-ClParam $E 'wantState'))
}
# Hyper-V's own migration job of the virtual machine on this host, submitted since the step began, while it is still going; or $null. A live
# move is one of these on the owner node (S12).
function Get-ClVmJob($E, $Step) {
    $id = Find-MigrationJob (Get-ClParam $E 'vmId') $Step.startingAt
    if ([string]::IsNullOrEmpty([string]$id)) { return $null }
    return (Read-JobInfo ([string]$id))
}
function Invoke-Step-cluster_move-move($E, $Step, $X) {
    if ([int]$Step.attempt -gt 1) { Stop-With 'move_not_resumable' 'The move was interrupted and the cluster is not moving the role now. Nothing was started again: start a new move, which checks both nodes again.' }
    $g = Get-ClRole (Get-ClParam $E 'groupId')
    if ($null -eq $g -or -not (Test-ClSameNode (Get-ClOwner $g) (Get-ClNodeName))) { Stop-With 'role_not_here' 'This node no longer owns the virtual machine, so nothing was started.' }
    $name = [string](Get-Cluster -ErrorAction Stop).Name
    if ((Get-ClCauRunning $name) -ne $false) { Stop-With 'cau_running' 'A Cluster-Aware Updating run is in progress, or this node cannot say: nothing was started.' }
    $type = 'Live'
    if ((Get-ClParam $E 'type') -eq 'quick') { $type = 'Quick' }
    $vm = Get-VmCimNow (Get-ClParam $E 'vmId')
    $state = $null
    if ($null -ne $vm) { $state = $vm.enabledState }
    # Written before the move is asked for: the console offers Cancel only for a live move, while the virtual machine is here in this state.
    $null = Set-OpStep $E ([int]$Step.index) @{ startState = $state; moveType = (Get-ClParam $E 'type'); seenMoving = $false; idleSince = $null; cancelAsked = $false }
    $null = Save-OpEntry $E $false
    $null = Move-ClusterVirtualMachineRole -InputObject $g -Node (Get-ClParam $E 'node') -MigrationType $type -Wait 0 -ErrorAction Stop
    return @{ jobId = (ConvertTo-PlainGuid ([string]$g.Id)); jobKind = 'cluster' }
}
function Test-Step-cluster_move-move($E, $Step, $X) {
    if (Get-ClArrived $E) { return 'done' }
    return 'notdone'
}
function Find-Step-cluster_move-move($E, $Step, $X) {
    $at = Get-ClWhere (Get-ClParam $E 'groupId')
    if ($null -eq $at) { return $null }
    $job = Get-ClVmJob $E $Step
    if ($at.state -eq 'pending' -or ($null -ne $job -and $job.found -and (Test-JobActive ([int]$job.jobState)))) { return (ConvertTo-PlainGuid (Get-ClParam $E 'groupId')) }
    return $null
}
# How long a role may look settled and not arrived before the move counts as ended without success: after it was seen moving, and when it
# never was (the cluster may take a moment to begin).
function Get-ClGraceSeconds([bool]$Seen) { if ($Seen) { return 30 }; return 180 }
function New-ClJobView([int]$State, [int]$Percent, [string]$Text) {
    return [pscustomobject][ordered]@{ found = $true; jobState = $State; percent = $Percent; errorCode = 0; errorDescription = $Text; readAt = (Get-NowText) }
}
# The move as a job the runner can watch (the CIM job states: 4 running, 7 done, 8 canceled, 10 failed), read from the role's owner node and
# state. "Done" is the target node owning it in the state it had.
function Read-Job-cluster_move-move($E, $Step, $X) {
    $at = $null
    try { $at = Get-ClWhere (Get-ClParam $E 'groupId') } catch {
        # The cluster did not answer this time: nothing is decided from that.
        return (New-ClJobView 4 0 '')
    }
    if ($null -eq $at) { return [pscustomobject][ordered]@{ found = $false; jobState = 0; percent = 0; errorCode = 0; errorDescription = ''; readAt = (Get-NowText) } }
    $job = Get-ClVmJob $E $Step
    $busy = ($null -ne $job -and $job.found -and (Test-JobActive ([int]$job.jobState)))
    $percent = 0
    if ($busy) { $percent = [int]$job.percent }
    $arrived = ((Test-ClSameNode $at.owner (Get-ClParam $E 'node')) -and $at.state -eq (Get-ClParam $E 'wantState'))
    if ($arrived -and -not $busy) { return (New-ClJobView 7 100 '') }
    if ($busy -or $at.state -eq 'pending') {
        Set-Prop $Step 'seenMoving' $true
        Set-Prop $Step 'idleSince' $null
        return (New-ClJobView 4 $percent '')
    }
    $since = ConvertTo-UtcTime (Get-Prop $Step 'idleSince')
    if ($null -eq $since) { Set-Prop $Step 'idleSince' (Get-NowText); $since = [datetime]::UtcNow }
    if (([datetime]::UtcNow - $since).TotalSeconds -lt (Get-ClGraceSeconds ((Get-Prop $Step 'seenMoving') -eq $true))) { return (New-ClJobView 4 $percent '') }
    Set-ClEndSafe $E $at
    $here = Test-ClSameNode $at.owner (Get-ClNodeName)
    if ($here -and (Get-Prop $Step 'cancelAsked') -eq $true) { return (New-ClJobView 8 0 '') }
    $text = 'The cluster did not complete the move: the role is ' + $at.state + ' on ' + $at.owner + '.'
    if ($null -ne $job -and $job.found -and [string]$job.errorDescription -ne '') { $text = $text + ' ' + [string]$job.errorDescription }
    if ($at.state -ne 'online' -and $at.state -ne (Get-ClParam $E 'wantState')) { $text = $text + ' Start it from the Cluster section.' }
    return (New-ClJobView 10 0 $text)
}
# Where the virtual machine was left when the move ended without success.
function Set-ClEndSafe($E, $At) {
    $code = 'cluster_move.not_moved'
    $text = 'The move did not happen: the role is ' + $At.state + ' on ' + $At.owner + '.'
    if ($At.state -ne 'online' -and $At.state -ne (Get-ClParam $E 'wantState')) {
        $code = 'cluster_move.role_offline'
        $text = 'The role is ' + $At.state + ' on ' + $At.owner + ': the virtual machine is not running. Start it from the Cluster section.'
    }
    Set-Prop $E 'safeState' ([pscustomobject][ordered]@{ code = $code; text = $text })
}
function Get-Safe-cluster_move($E, $Step = $null, $X = $null) {
    return [pscustomobject]@{ code = 'cluster_move.move'; text = 'The cluster is moving the role. A live migration that fails or is canceled leaves it running on this node; a quick migration that fails can leave it offline on either node, and Start in the Cluster section brings it online.' }
}
