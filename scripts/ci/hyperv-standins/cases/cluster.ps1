# Cases for the failover cluster read (ADR-0115 section 7, W3-8a): cluster_status, the generated script, against stand-ins of the
# FailoverClusters and ClusterAwareUpdating cmdlets modeled on Microsoft's documented objects (ClusterNode, ClusterGroup, ClusterResource,
# ClusterSharedVolume and its SharedVolumeInfo, ClusterSharedVolumeState). No runner is a cluster node, so every case is a stand-in one; the
# real cluster is proven in the lab. Dot-sourced by scripts/ci/test-hyperv-helpers.ps1.

$ErrorActionPreference = 'Stop'

$script:ClStubs = @('Get-Service', 'Get-Module', 'Get-Cluster', 'Get-ClusterNode', 'Get-ClusterSharedVolume', 'Get-ClusterSharedVolumeState', 'Get-ClusterGroup', 'Get-ClusterResource', 'Get-ClusterParameter', 'Get-CauRun', 'Get-SmbServerConfiguration')

# Defines the cmdlets for one case from $global:ClModel and removes them after the body, so no other case file sees them.
function Invoke-WithCluster([hashtable]$Model, [scriptblock]$Body) {
    $global:ClModel = $Model
    function global:Get-Service { [CmdletBinding()] param($Name) if ($Name -ne 'ClusSvc') { return $null }; if ($null -eq $global:ClModel.service) { return $null }; return [pscustomobject]@{ Name = 'ClusSvc'; Status = $global:ClModel.service.status; StartType = $global:ClModel.service.start } }
    function global:Get-Module { [CmdletBinding()] param([switch]$ListAvailable, $Name) if ($global:ClModel.tools) { return [pscustomobject]@{ Name = $Name } } }
    function global:Get-Cluster { [CmdletBinding()] param() return [pscustomobject]@{ Name = 'CL1' } }
    function global:Get-ClusterNode { [CmdletBinding()] param() return $global:ClModel.nodes }
    function global:Get-ClusterSharedVolume { [CmdletBinding()] param() return $global:ClModel.volumes }
    function global:Get-ClusterSharedVolumeState { [CmdletBinding()] param() if ($null -eq $global:ClModel.access) { throw 'not available' }; return $global:ClModel.access }
    function global:Get-ClusterGroup { [CmdletBinding()] param() return $global:ClModel.groups }
    function global:Get-ClusterResource { [CmdletBinding()] param() return $global:ClModel.resources }
    function global:Get-ClusterParameter { [CmdletBinding()] param($InputObject, $Name) if ($null -eq $InputObject.VmID) { throw 'no such parameter' }; return [pscustomobject]@{ Name = $Name; Value = $InputObject.VmID } }
    # The file server's encryption: the model's value, or a node that cannot say when it has none (the real cmdlet is on Windows runners).
    function global:Get-SmbServerConfiguration { [CmdletBinding()] param() if ($null -eq $global:ClModel['smb']) { throw 'not available' }; return [pscustomobject]@{ EncryptData = $global:ClModel['smb'] } }
    function global:Get-CauRun { [CmdletBinding()] param($ClusterName) if ($global:ClModel.cau -eq 'error') { throw 'the role is not there' }; return $global:ClModel.cau }
    try { & $Body } finally { foreach ($f in $script:ClStubs) { Remove-Item -LiteralPath "function:\$f" -ErrorAction SilentlyContinue }; $global:ClModel = $null }
}

function New-ClModel {
    $g1 = [guid]::NewGuid().ToString()
    $g2 = [guid]::NewGuid().ToString()
    $vm1 = [guid]::NewGuid().ToString().ToUpperInvariant()
    $node = { param($n) [pscustomobject]@{ Name = $n } }
    return @{
        service = @{ status = 'Running'; start = 'Automatic' }
        tools = $true
        vm1 = $vm1
        g1 = $g1
        nodes = @([pscustomobject]@{ Name = 'NODE2'; State = 'Paused' }, [pscustomobject]@{ Name = 'NODE1'; State = 'Up' })
        volumes = @(
            [pscustomobject]@{ Name = 'Cluster Disk 1'; Id = 'aaaa'; State = 'Online'; OwnerNode = (& $node 'NODE1'); SharedVolumeInfo = @([pscustomobject]@{ FriendlyVolumeName = 'C:\ClusterStorage\Volume1'; Partition = [pscustomobject]@{ Size = 500GB; FreeSpace = 200GB } }) }
            [pscustomobject]@{ Name = 'Cluster Disk 2'; Id = 'bbbb'; State = 'Offline'; OwnerNode = (& $node 'NODE2'); SharedVolumeInfo = @() }
        )
        access = @(
            [pscustomobject]@{ Name = 'Cluster Disk 1'; Node = 'NODE1'; StateInfo = 'Direct' }
            [pscustomobject]@{ Name = 'Cluster Disk 1'; Node = 'NODE2'; StateInfo = 'FileSystemRedirected' }
        )
        groups = @(
            [pscustomobject]@{ Name = 'web'; Id = $g1; GroupType = 'VirtualMachine'; State = 'Online'; OwnerNode = (& $node 'NODE1') }
            [pscustomobject]@{ Name = 'db'; Id = $g2; GroupType = 'VirtualMachine'; State = 'Failed'; OwnerNode = (& $node 'NODE2') }
            [pscustomobject]@{ Name = 'Cluster Group'; Id = [guid]::NewGuid().ToString(); GroupType = 'Cluster'; State = 'Online'; OwnerNode = (& $node 'NODE1') }
        )
        resources = @(
            [pscustomobject]@{ Name = 'Virtual Machine web'; ResourceType = 'Virtual Machine'; OwnerGroup = [pscustomobject]@{ Id = $g1 }; VmID = $vm1; State = 'Offline' }
            [pscustomobject]@{ Name = 'Virtual Machine Configuration web'; ResourceType = 'Virtual Machine Configuration'; OwnerGroup = [pscustomobject]@{ Id = $g1 }; VmID = $null; State = 'Online' }
            [pscustomobject]@{ Name = 'Virtual Machine db'; ResourceType = 'Virtual Machine'; OwnerGroup = [pscustomobject]@{ Id = $g2 }; VmID = $null; State = 'Offline' }
        )
        cau = 'RunNotInProgress'
    }
}
function Get-ClData($R) {
    if ($R.ok -ne $true) { throw "refused: $($R.error.code): $($R.error.message)" }
    return $R.data
}

Case 'cluster_status: nodes, volumes and virtual machine roles, each role with the ID of its machine' 'standin' {
    $m = New-ClModel
    Invoke-WithCluster $m {
        $d = Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})
        Check 'state' $d.state 'ok'
        Check 'name' $d.name 'CL1'
        Check 'nodes by name' @($d.nodes | ForEach-Object { $_.name + '=' + $_.state }) @('NODE1=up', 'NODE2=paused')
        Check 'a volume one node reaches through another is redirected' @($d.volumes[0].redirected, $d.volumes[0].sizeBytes, $d.volumes[0].freeBytes) @($true, [long]500GB, [long]200GB)
        Check 'a volume that is offline has unknown sizes and access, not zero' @($d.volumes[1].sizeBytes, $d.volumes[1].freeBytes, $d.volumes[1].redirected, $d.volumes[1].state) @($null, $null, $null, 'offline')
        Check 'only virtual machine roles, by name' @($d.roles | ForEach-Object { $_.name }) @('db', 'web')
        Check 'the role names its machine by ID, and none where the resource gave none' @($d.roles[0].vmId, $d.roles[1].vmId) @('', $m.vm1.ToLowerInvariant())
        Check 'the group ID' $d.roles[1].groupId $m.g1
        Check 'no run is in progress' $d.cauRunning $false
        Check 'what decides a move''s encryption is unknown where it cannot be read' $d.smbEncryption $null
        Check 'not cut' $d.truncated $false
    }
    $m['smb'] = $true
    Invoke-WithCluster $m {
        Check 'the file server''s encryption where it can be read' (Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})).smbEncryption $true
    }
}

Case 'cluster_status: a CAU run is running, not running, or unknown, and an access that cannot be read is unknown' 'standin' {
    $m = New-ClModel
    $m.cau = [pscustomobject]@{ RunId = [guid]::NewGuid() }
    $m.access = $null
    Invoke-WithCluster $m {
        $d = Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})
        Check 'a run' $d.cauRunning $true
        Check 'access unknown' $d.volumes[0].redirected $null
        $global:ClModel.cau = 'error'
        Check 'no answer is unknown' (Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})).cauRunning $null
    }
}

Case 'cluster_status: no cluster, a stopped Cluster service and a missing module are said, with empty lists' 'standin' {
    foreach ($t in @(
            @{ service = $null; tools = $true; want = 'not_clustered' }
            @{ service = @{ status = 'Stopped'; start = 'Disabled' }; tools = $true; want = 'not_clustered' }
            @{ service = @{ status = 'Stopped'; start = 'Automatic' }; tools = $true; want = 'service_stopped' }
            @{ service = @{ status = 'Running'; start = 'Automatic' }; tools = $false; want = 'tools_missing' })) {
        $m = New-ClModel
        $m.service = $t.service
        $m.tools = $t.tools
        Invoke-WithCluster $m {
            $d = Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})
            Check 'state' $d.state $t.want
            Check 'nothing is listed' @(@($d.nodes).Count, @($d.volumes).Count, @($d.roles).Count) @(0, 0, 0)
            Check 'and nothing is said about a run' $d.cauRunning $null
        }
    }
}

Case 'cluster_status: only a role whose configuration resource is offline too is stopped as a whole' 'standin' {
    $m = New-ClModel
    $m.groups | ForEach-Object { $_.State = 'Offline' }
    Invoke-WithCluster $m {
        $d = Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})
        Check 'turned off, its configuration online' $d.roles[1].stopped $false
        ($global:ClModel.resources | Where-Object { $_.ResourceType -eq 'Virtual Machine Configuration' }).State = 'Offline'
        $d = Get-ClData (Invoke-HvScript 'cluster' 'cluster_status' @{})
        Check 'stopped as a whole' $d.roles[1].stopped $true
        Check 'a role with no such resource is not said to be stopped' $d.roles[0].stopped $false
    }
}
