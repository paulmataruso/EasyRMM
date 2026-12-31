# Cases for the Hyper-V switch and adapter scripts (ADR-0099, WP-N): the generated files in
# server/internal/winmod/hyperv/network/scripts, run with their parameters on standard input through Invoke-HvScript (harness.ps1).
# Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# A hosted runner has real Hyper-V: switches (private and internal), adapters, VLANs and guards all run against it, and a VM with no
# operating system starts, so an adapter is added and changed on a running Generation 2 VM for real. The stand-ins cover only what a
# runner cannot show: an External switch (it would take the runner's own network), a failover cluster node, a clustered VM and a
# Generation 1 VM that runs.

$ErrorActionPreference = 'Stop'

function Invoke-Nw([string]$Action, $Params = @{}) { return (Invoke-HvScript 'network' $Action $Params) }
function New-NwSwitch([string]$Label, [string]$Type = 'Private') { return (Hyper-V\New-VMSwitch -Name (New-HvName $Label) -SwitchType $Type) }
# A VM the real New-VM makes has one adapter already; the cases start from none, so what they add is what they count.
function New-NwVm([string]$Label, [int]$Generation = 2) {
    $vm = Hyper-V\New-VM -Name (New-HvName $Label) -Generation $Generation -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder "nw-$Label")
    if ((Get-HvCommandSource 'Get-VM') -eq 'real') { foreach ($a in @(Hyper-V\Get-VMNetworkAdapter -VM $vm)) { Hyper-V\Remove-VMNetworkAdapter -VMNetworkAdapter $a } }
    return $vm
}
function Get-NwId($Object) { return ([string]$Object.Id).ToLowerInvariant() }
function Get-NwSwitches([string]$Id) { return @(Hyper-V\Get-VMSwitch -Id ([guid]$Id) -ErrorAction SilentlyContinue) }
function Get-NwAdapters($Vm) { return @(Hyper-V\Get-VMNetworkAdapter -VM (Hyper-V\Get-VM -Id $Vm.Id)) }
# A switch's property as Hyper-V shows it once it has settled: Get-VMSwitch can hand back the object this process read a moment ago, so a
# read just after the script changed the switch may show the old value. Waits up to 30 seconds for $Want; a value that never comes fails.
function Get-NwSwitchValue([string]$Id, [string]$Prop, [string]$Want) {
    $until = [datetime]::UtcNow.AddSeconds(30)
    while ($true) {
        $s = @(Get-NwSwitches $Id)
        $v = '(no switch)'
        if ($s.Count -gt 0) { $v = [string]$s[0].$Prop }
        if ($v -ceq $Want -or [datetime]::UtcNow -ge $until) { return $v }
        Start-Sleep -Milliseconds 500
    }
}
function Get-NwSwitchCount([string]$Id) { return @(Hyper-V\Get-VMSwitch -Id ([guid]$Id) -ErrorAction SilentlyContinue).Count }
function Get-NwAdapterCount($Vm) { return @(Hyper-V\Get-VMNetworkAdapter -VM (Hyper-V\Get-VM -Id $Vm.Id)).Count }
function Assert-NwOk([string]$Step, $R) {
    if ($R.ok -ne $true) { throw "$Step refused: $($R.error.code): $($R.error.message)" }
    Check "$Step done" $R.data.done $true
}
function Assert-NwRefused([string]$Step, $R, [string]$Code) { Check "$Step code" (Get-HvCode $R) $Code }
function Get-NwRow($List, [string]$Id) { return @($List.data.switches | Where-Object { $_.id -eq $Id })[0] }

# --- reads (both backends)
Case 'switch_list reads a switch with its type, its notes and how many virtual machines are on it' 'hyperv' {
    $sw = New-NwSwitch 'list' 'Private'
    $r = Invoke-Nw 'switch_list'
    Check-True 'the list answers' ($r.ok -eq $true)
    $row = Get-NwRow $r (Get-NwId $sw)
    Check 'name' $row.name ([string]$sw.Name)
    Check 'type' $row.type 'private'
    Check 'no virtual machine yet' $row.vmCount 0
    Check 'a private switch is not shared with the host' $row.allowManagementOS $false
    Check 'the host is not a cluster node' $r.data.clusterNode $false
    Check-True 'the physical adapters are listed' ($null -ne $r.data.PSObject.Properties['adapters'])
    $vm = New-NwVm 'list'
    Hyper-V\Add-VMNetworkAdapter -VM $vm -SwitchName $sw.Name
    Check 'one virtual machine on it' (Get-NwRow (Invoke-Nw 'switch_list') (Get-NwId $sw)).vmCount 1
}

Case 'switch_remove refuses a switch a virtual machine is on, with nothing changed' 'hyperv' {
    $sw = New-NwSwitch 'use' 'Private'
    $vm = New-NwVm 'use'
    Hyper-V\Add-VMNetworkAdapter -VM $vm -SwitchName $sw.Name
    $r = Invoke-Nw 'switch_remove' @{ switchId = (Get-NwId $sw); switchName = [string]$sw.Name }
    Assert-NwRefused 'remove a switch in use' $r 'switch_in_use'
    Check 'the switch is still there' (Get-NwSwitchCount (Get-NwId $sw)) 1
    Check 'the adapter is still on it' ([string](Get-NwAdapters $vm)[0].SwitchName) ([string]$sw.Name)
}

Case 'a request that names no switch, a switch that is gone or a name that is a pattern changes nothing' 'hyperv' {
    $sw = New-NwSwitch 'ref' 'Private'
    Assert-NwRefused 'no switch named' (Invoke-Nw 'switch_remove' '{}') 'invalid_params'
    Assert-NwRefused 'a wildcard in the ID' (Invoke-Nw 'switch_remove' @{ switchId = '*'; switchName = [string]$sw.Name }) 'not_found'
    Assert-NwRefused 'an ID that is not there' (Invoke-Nw 'switch_remove' @{ switchId = ([guid]::NewGuid().ToString()); switchName = 'x' }) 'not_found'
    Assert-NwRefused 'a renamed switch' (Invoke-Nw 'switch_remove' @{ switchId = (Get-NwId $sw); switchName = 'another name' }) 'switch_renamed'
    Assert-NwRefused 'a name that is a wildcard' (Invoke-Nw 'switch_create' @{ name = '*'; switchType = 'private' }) 'invalid_params'
    Assert-NwRefused 'a name with a bracket' (Invoke-Nw 'switch_create' @{ name = 'a[b]'; switchType = 'private' }) 'invalid_params'
    Assert-NwRefused 'an external switch cannot be made here' (Invoke-Nw 'switch_create' @{ name = (New-HvName 'ext'); switchType = 'external' }) 'invalid_params'
    Assert-NwRefused 'a name that exists, in another case' (Invoke-Nw 'switch_create' @{ name = ([string]$sw.Name).ToUpperInvariant(); switchType = 'private' }) 'exists'
    Check 'the switch is still there' (Get-NwSwitchCount (Get-NwId $sw)) 1
}

# --- switches on real Hyper-V
Case 'switch_create makes a private and an internal switch, with notes' 'real' {
    $name = New-HvName 'create'
    $r = Invoke-Nw 'switch_create' @{ name = $name; switchType = 'private'; notes = 'made by a test' }
    Assert-NwOk 'create private' $r
    Check 'type' $r.data.switch.type 'private'
    Check 'notes' $r.data.switch.notes 'made by a test'
    Check 'not a cluster node' $r.data.clusterNode $false
    Check 'nothing before' $r.data.old $null
    $real = Get-NwSwitches $r.data.switch.id
    Check 'Hyper-V has it' (Get-NwSwitchCount $r.data.switch.id) 1
    Check 'Hyper-V type' ([string]$real[0].SwitchType) 'Private'
    Check 'Hyper-V notes' ([string]$real[0].Notes) 'made by a test'
    $name2 = New-HvName 'create'
    $r = Invoke-Nw 'switch_create' @{ name = $name2; switchType = 'internal' }
    Assert-NwOk 'create internal' $r
    Check 'Hyper-V type, internal' ([string](Get-NwSwitches $r.data.switch.id)[0].SwitchType) 'Internal'
    Assert-NwRefused 'the same name again' (Invoke-Nw 'switch_create' @{ name = $name; switchType = 'private' }) 'exists'
}

Case 'switch_set renames, changes the notes, and changes private to internal and back' 'real' {
    $sw = New-NwSwitch 'set' 'Internal'
    $id = Get-NwId $sw
    $old = [string]$sw.Name
    $new = New-HvName 'renamed'
    $r = Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $old; newName = $new; notes = 'n1' }
    Assert-NwOk 'rename and notes' $r
    Check 'the row says the new name' $r.data.switch.name $new
    Check-True 'old holds the old name' ($r.data.old.Contains($old))
    Check-True 'new holds the new name' ($r.data.new.Contains($new))
    Check 'Hyper-V name' (Get-NwSwitchValue $id 'Name' $new) $new
    Check 'Hyper-V notes' (Get-NwSwitchValue $id 'Notes' 'n1') 'n1'
    Assert-NwRefused 'the old name is stale' (Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $old; notes = 'x' }) 'switch_renamed'
    $r = Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $new; switchType = 'private' }
    Assert-NwOk 'internal to private' $r
    Check 'private now' (Get-NwSwitchValue $id 'SwitchType' 'Private') 'Private'
    $r = Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $new; switchType = 'internal' }
    Assert-NwOk 'private to internal' $r
    Check 'the result says internal' $r.data.switch.type 'internal'
    Check 'internal again' (Get-NwSwitchValue $id 'SwitchType' 'Internal') 'Internal'
    $r = Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $new; notes = '' }
    Assert-NwOk 'the notes cleared' $r
    Check 'no notes' (Get-NwSwitchValue $id 'Notes' '') ''
    $other = New-NwSwitch 'other' 'Private'
    Assert-NwRefused 'a name another switch has' (Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $new; newName = ([string]$other.Name).ToUpperInvariant() }) 'exists'
    Assert-NwRefused 'a name that is a wildcard' (Invoke-Nw 'switch_set' @{ switchId = $id; switchName = $new; newName = 'a*' }) 'invalid_params'
    Check 'the name is as it was' ([string](Get-NwSwitches $id)[0].Name) $new
}

Case 'switch_remove removes an unused switch and keeps one it was not asked to' 'real' {
    $gone = New-NwSwitch 'gone' 'Internal'
    $kept = New-NwSwitch 'kept' 'Private'
    $r = Invoke-Nw 'switch_remove' @{ switchId = (Get-NwId $gone); switchName = [string]$gone.Name }
    Assert-NwOk 'remove' $r
    Check 'gone' (Get-NwSwitchCount (Get-NwId $gone)) 0
    Check 'the other stays' (Get-NwSwitchCount (Get-NwId $kept)) 1
    Check-True 'old holds what was removed' ($r.data.old.Contains([string]$gone.Name))
}

# --- an External switch, a cluster node and clustered or Generation 1 VMs, on the stand-ins
Case 'an External switch is listed, and every change or removal of it is refused with no change' 'standin' {
    $ext = Hyper-V\New-VMSwitch -Name (New-HvName 'ext') -NetAdapterName 'Test adapter'
    $id = Get-NwId $ext
    $row = Get-NwRow (Invoke-Nw 'switch_list') $id
    Check 'listed as external' $row.type 'external'
    Check 'with its adapter' $row.boundAdapter 'Test adapter'
    foreach ($change in @(@{ newName = 'renamed' }, @{ notes = 'x' }, @{ switchType = 'private' })) {
        $q = @{ switchId = $id; switchName = [string]$ext.Name }
        foreach ($k in $change.Keys) { $q[$k] = $change[$k] }
        Assert-NwRefused "change $($change.Keys -join ',')" (Invoke-Nw 'switch_set' $q) 'external_type_change'
    }
    Assert-NwRefused 'remove' (Invoke-Nw 'switch_remove' @{ switchId = $id; switchName = [string]$ext.Name }) 'external_switch'
    Check 'still there, unchanged' (Get-NwSwitchCount $id) 1
    Check 'still its name' ([string](Get-NwSwitches $id)[0].Name) ([string]$ext.Name)
}

Case 'on a cluster node a create warns, and a rename or a removal is refused with no change' 'standin' {
    $sw = New-NwSwitch 'cl' 'Private'
    function global:Get-Service { param($Name, $ErrorAction) if ($Name -eq 'ClusSvc') { return [pscustomobject]@{ Name = 'ClusSvc'; Status = 4 } } return $null }
    try {
        Check 'the list says cluster node' (Invoke-Nw 'switch_list').data.clusterNode $true
        $r = Invoke-Nw 'switch_create' @{ name = (New-HvName 'clnew'); switchType = 'private' }
        Assert-NwOk 'create on a cluster node' $r
        Check 'with the warning' $r.data.clusterNode $true
        Assert-NwRefused 'rename' (Invoke-Nw 'switch_set' @{ switchId = (Get-NwId $sw); switchName = [string]$sw.Name; newName = (New-HvName 'x') }) 'clustered_host'
        $r = Invoke-Nw 'switch_remove' @{ switchId = (Get-NwId $sw); switchName = [string]$sw.Name }
        Assert-NwRefused 'remove' $r 'clustered_host'
        Check 'it names the tool that does it' $r.error.message 'This computer is a cluster node, where a switch must have the same name on every node, so EasyRMM does not change it there. Change it with Hyper-V Manager on each node.'
        Check 'untouched' (Get-NwSwitchCount (Get-NwId $sw)) 1
    } finally { Remove-Item function:\Get-Service -ErrorAction SilentlyContinue }
}

Case 'a clustered VM is refused by every adapter script and nothing changes' 'standin' {
    $vm = New-NwVm 'cl'
    $vm.IsClustered = $true
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; adapterId = ([guid]::NewGuid().ToString()); disconnect = $true }
    foreach ($a in 'vm_nic_add', 'vm_nic_remove', 'vm_nic_set') { Assert-NwRefused $a (Invoke-Nw $a $q) 'clustered_vm' }
    Check 'no adapter was added' (Get-NwAdapterCount $vm) 0
}

Case 'of a clustered VM''s adapter only "protected network" is changed, and only by itself' 'standin' {
    $vm = New-NwVm 'clp'
    Hyper-V\Add-VMNetworkAdapter -VM $vm -Name 'Network Adapter'
    $vm.IsClustered = $true
    $id = ([string](@(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].Id)).Split('\')[-1]
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; adapterId = $id; clusterMonitored = $false }
    $r = Invoke-Nw 'vm_nic_set' $q
    Assert-NwOk 'protected network off' $r
    Check 'off' @($r.data.adapter.clusterMonitored, (@(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].ClusterMonitored)) @($false, $false)
    Assert-NwRefused 'with another change' (Invoke-Nw 'vm_nic_set' ($q + @{ dhcpGuard = $true })) 'clustered_vm'
}

Case 'a Generation 1 VM that runs takes no adapter; adding or removing needs it off' 'standin' {
    $vm = New-NwVm 'g1run' 1
    Hyper-V\Start-VM -VM $vm
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }
    Assert-NwRefused 'add to a running Gen 1 VM' (Invoke-Nw 'vm_nic_add' $q) 'vm_must_be_off'
    Assert-NwRefused 'remove from a running Gen 1 VM' (Invoke-Nw 'vm_nic_remove' ($q + @{ adapterId = ([guid]::NewGuid().ToString()) })) 'vm_must_be_off'
    Check 'no adapter' (Get-NwAdapterCount $vm) 0
}

# --- refusals that make no change (both backends)
Case 'a switch that is gone, a pattern for an adapter name and an adapter that is not there refuse before any change' 'hyperv' {
    $vm = New-NwVm 'ref'
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }
    Assert-NwRefused 'a switch that is gone' (Invoke-Nw 'vm_nic_add' ($q + @{ switchId = ([guid]::NewGuid().ToString()) })) 'switch_missing'
    Assert-NwRefused 'a wildcard adapter name' (Invoke-Nw 'vm_nic_add' ($q + @{ adapterName = '*' })) 'invalid_params'
    Assert-NwRefused 'an adapter that is not there, removed' (Invoke-Nw 'vm_nic_remove' ($q + @{ adapterId = ([guid]::NewGuid().ToString()) })) 'not_found'
    Assert-NwRefused 'an adapter that is not there, changed' (Invoke-Nw 'vm_nic_set' ($q + @{ adapterId = ([guid]::NewGuid().ToString()); disconnect = $true })) 'not_found'
    Assert-NwRefused 'a renamed VM' (Invoke-Nw 'vm_nic_add' @{ vmId = ([string]$vm.Id); vmName = 'another name' }) 'vm_renamed'
    Assert-NwRefused 'no VM named' (Invoke-Nw 'vm_nic_add' '{}') 'invalid_params'
    Check 'no adapter was added' (Get-NwAdapterCount $vm) 0
}

# --- adapters on real Hyper-V
Case 'adapters on a running Generation 2 VM: add, VLAN, guards, disconnect, connect, remove; and a static address needs the VM off' 'real' {
    $sw = New-NwSwitch 'nic' 'Private'
    $vm = New-NwVm 'nic' 2
    Hyper-V\Start-VM -VM $vm
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }
    $r = Invoke-Nw 'vm_nic_add' ($q + @{ switchId = (Get-NwId $sw); adapterName = 'Backup' })
    Assert-NwOk 'add to a running VM' $r
    Check 'name' $r.data.adapter.name 'Backup'
    Check 'connected' $r.data.adapter.connected $true
    Check 'on the switch' $r.data.adapter.switchName ([string]$sw.Name)
    Check 'the VM row' $r.data.row.id (Get-NwId $vm)
    Check 'Hyper-V has one adapter' (Get-NwAdapterCount $vm) 1
    $nic = $q + @{ adapterId = [string]$r.data.adapter.id }

    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ vlanMode = 'access'; vlanId = 20 })
    Assert-NwOk 'VLAN 20 while running' $r
    Check 'VLAN mode' $r.data.adapter.vlanMode 'access'
    Check 'VLAN id' $r.data.adapter.vlanId 20
    Check 'Hyper-V VLAN' ([int](Hyper-V\Get-VMNetworkAdapterVlan -VMNetworkAdapter (Get-NwAdapters $vm)[0]).AccessVlanId) 20
    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ vlanMode = 'untagged' })
    Assert-NwOk 'untagged' $r
    Check 'untagged' $r.data.adapter.vlanMode 'untagged'

    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ macSpoofing = $true; dhcpGuard = $true; routerGuard = $true })
    Assert-NwOk 'guards on' $r
    Check 'spoofing, DHCP and router guard on' @($r.data.adapter.macSpoofing, $r.data.adapter.dhcpGuard, $r.data.adapter.routerGuard) @($true, $true, $true)
    Check 'Hyper-V spoofing' ([string](Get-NwAdapters $vm)[0].MacAddressSpoofing) 'On'
    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ macSpoofing = $false; dhcpGuard = $false; routerGuard = $false })
    Assert-NwOk 'guards off' $r
    Check 'all off' @($r.data.adapter.macSpoofing, $r.data.adapter.dhcpGuard, $r.data.adapter.routerGuard) @($false, $false, $false)

    $before = Invoke-Nw 'vm_nic_set' ($nic + @{ macMode = 'static'; mac = '00:15:5D:AA:BB:01' })
    Assert-NwRefused 'a static address while running' $before 'vm_must_be_off'
    Check 'the address is still dynamic' ([bool](Get-NwAdapters $vm)[0].DynamicMacAddressEnabled) $true

    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ disconnect = $true })
    Assert-NwOk 'disconnect' $r
    Check 'disconnected' $r.data.adapter.connected $false
    Check 'Hyper-V has no switch' ([string](Get-NwAdapters $vm)[0].SwitchName) ''
    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ switchId = (Get-NwId $sw) })
    Assert-NwOk 'connect' $r
    Check 'connected again' $r.data.adapter.connected $true
    Assert-NwRefused 'a switch that is gone' (Invoke-Nw 'vm_nic_set' ($nic + @{ switchId = ([guid]::NewGuid().ToString()) })) 'switch_missing'
    Check 'the switch has one VM, so it cannot be removed' (Get-NwRow (Invoke-Nw 'switch_list') (Get-NwId $sw)).vmCount 1

    $r = Invoke-Nw 'vm_nic_remove' $nic
    Assert-NwOk 'remove from a running VM' $r
    Check 'no adapter left' (Get-NwAdapterCount $vm) 0

    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
    $r = Invoke-Nw 'vm_nic_add' $q
    Assert-NwOk 'add with no switch' $r
    Check 'not connected' $r.data.adapter.connected $false
    $nic = $q + @{ adapterId = [string]$r.data.adapter.id }
    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ macMode = 'static'; mac = '00-15-5D-AA-BB-02' })
    Assert-NwOk 'a static address with the VM off' $r
    Check 'static' $r.data.adapter.dynamicMac $false
    Check 'the address' $r.data.adapter.mac '00:15:5d:aa:bb:02'
    $r = Invoke-Nw 'vm_nic_set' ($nic + @{ macMode = 'dynamic' })
    # Windows Server 2025 cannot turn a fixed address back to automatic with any API (Hyper-V answers "Invalid MAC address" for the
    # all-zero dynamic address); older Hyper-V can. Either way the answer is clean: it is done, or it is refused and nothing changed.
    if ($r.ok -eq $true) {
        Check 'dynamic' $r.data.adapter.dynamicMac $true
    } else {
        Assert-NwRefused 'dynamic again, where Hyper-V cannot' $r 'not_supported'
        Check 'the address is still the fixed one' (Get-NwAdapters $vm)[0].MacAddress '00155DAABB02'
    }
}

Case 'a Generation 1 VM that is off takes an adapter' 'real' {
    $vm = New-NwVm 'g1' 1
    $r = Invoke-Nw 'vm_nic_add' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }
    Assert-NwOk 'add to a Gen 1 VM that is off' $r
    Check 'one adapter' (Get-NwAdapterCount $vm) 1
}

# =====================================================================================================================================
# WP-X: external virtual switches. A real hosted runner cannot show these (an external switch would take its own network), so every case
# is a stand-in case. The host-side cmdlets (Get-NetAdapter and the rest) are stubbed as global functions for the length of one case and
# removed after it; nothing here reaches the runner's network, its registry or its task scheduler: every refusal comes before anything is
# armed, and the arming that is refused (an AllSigned machine policy) is refused before it writes anything.
# =====================================================================================================================================
$nwRepo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
$null = Use-HvLib 'network'
$null = Import-HvFunctions (Join-Path $nwRepo 'server/internal/winmod/hyperv/network/src/external.txt')
$global:NwSpareGuid = '11111111-2222-3333-4444-555555555555'
$global:NwOldGuid = '66666666-7777-8888-9999-aaaaaaaaaaaa'
$global:NwStubs = @('Get-NetAdapter', 'Get-NetLbfoTeamMember', 'Get-NetIPAddress', 'Get-NetRoute', 'Get-DnsClientServerAddress', 'Find-NetRoute', 'Get-NetTCPConnection', 'Get-Process', 'Get-Service', 'Get-ExecutionPolicy', 'Import-HyperV')

# What the stubbed host says. nics are the physical adapters (name, description, GUID, interface index, VLAN); vnics the host's own virtual
# Ethernet adapters; ips the addresses; team the descriptions of the adapters in a team; routeIf the interface the host's connection to its
# server leaves by; agent whether an agent process has an established connection.
function Use-NwHost([hashtable]$Over = @{}) {
    $h = @{
        nics = @(
            [pscustomobject]@{ Name = 'Ethernet 2'; InterfaceDescription = 'Intel Spare NIC'; InterfaceGuid = ('{' + $global:NwSpareGuid + '}'); ifIndex = 12; VlanID = 0; Status = 'Up' }
            [pscustomobject]@{ Name = 'Ethernet 1'; InterfaceDescription = 'Intel Old NIC'; InterfaceGuid = ('{' + $global:NwOldGuid + '}'); ifIndex = 11; VlanID = 0; Status = 'Up' }
        )
        vnics = @(); ips = @(); team = @(); routeIf = 99; agent = $true; cluster = $false; policy = 'Unrestricted'
    }
    foreach ($k in $Over.Keys) { $h[$k] = $Over[$k] }
    # each case starts from an empty model: a switch an earlier case left on an adapter would hold it
    Hyper-V\Reset-StandIn
    $global:NwHost = $h
    function global:Get-NetAdapter {
        param([switch]$Physical, [switch]$IncludeHidden, $Name, $ErrorAction)
        $all = @($global:NwHost.nics)
        if ($IncludeHidden) { $all = @($all) + @($global:NwHost.vnics) }
        return $all
    }
    function global:Get-NetLbfoTeamMember { param($ErrorAction) foreach ($d in @($global:NwHost.team)) { [pscustomobject]@{ InterfaceDescription = [string]$d } } }
    function global:Get-NetIPAddress {
        param($InterfaceIndex, $AddressFamily, $IPAddress, $ErrorAction)
        foreach ($a in @($global:NwHost.ips)) { if ($a.InterfaceIndex -eq $InterfaceIndex) { $a } }
    }
    function global:Get-NetRoute { param($InterfaceIndex, $DestinationPrefix, $ErrorAction) }
    function global:Get-DnsClientServerAddress { param($InterfaceIndex, $AddressFamily, $ErrorAction) }
    function global:Find-NetRoute { param($RemoteIPAddress, $ErrorAction) if ($null -eq $global:NwHost.routeIf) { return }; return [pscustomobject]@{ InterfaceIndex = [int]$global:NwHost.routeIf } }
    function global:Get-NetTCPConnection {
        param($State, $ErrorAction)
        if ($global:NwHost.agent) { [pscustomobject]@{ OwningProcess = 4242; RemoteAddress = '203.0.113.9'; RemotePort = 443; LocalPort = 50000 } }
    }
    function global:Get-Process { param($Name, $ErrorAction) if ($global:NwHost.agent) { [pscustomobject]@{ Id = 4242 } } }
    function global:Get-Service {
        param($Name, $ErrorAction)
        if ($global:NwHost.cluster -and $Name -eq 'ClusSvc') { return [pscustomobject]@{ Name = 'ClusSvc'; Status = 4 } }
        return $null
    }
    function global:Get-ExecutionPolicy { param($Scope) return [string]$global:NwHost.policy }
    function global:Import-HyperV { }
}
function Remove-NwHost {
    foreach ($n in $global:NwStubs) { Remove-Item -LiteralPath ('function:\' + $n) -ErrorAction SilentlyContinue }
    $global:NwHost = $null
    # the real hvlib helper comes back for the cases that follow
    $null = Use-HvLib 'network'
}
function New-NwExt([hashtable]$More = @{}) {
    $q = @{ name = (New-HvName 'ext'); adapterId = ('{' + $global:NwSpareGuid + '}'); opId = ([guid]::NewGuid().ToString()); windowSeconds = 180 }
    foreach ($k in $More.Keys) { $q[$k] = $More[$k] }
    return $q
}
# A request for an existing switch: no name and no adapter unless the case gives them.
function New-NwExtOn($Sw, [hashtable]$More = @{}) {
    $q = New-NwExt @{ switchId = (Get-NwId $Sw); switchName = [string]$Sw.Name }
    foreach ($k in 'name', 'adapterId') { $q.Remove($k) }
    foreach ($k in $More.Keys) { $q[$k] = $More[$k] }
    return $q
}
function New-NwExternal([string]$Label = 'ext', [bool]$Shared = $true) {
    return (Hyper-V\New-VMSwitch -Name (New-HvName $Label) -NetAdapterInterfaceDescription 'Intel Old NIC' -AllowManagementOS $Shared)
}
function Test-NwUnchanged([int]$Count) { return (@(Hyper-V\Get-VMSwitch).Count -eq $Count) }
function New-NwHostNic([string]$Name) {
    return [pscustomobject]@{ Name = ('vEthernet (' + $Name + ')'); InterfaceDescription = 'Hyper-V Virtual Ethernet Adapter'; InterfaceGuid = '{00000000-0000-0000-0000-000000000030}'; ifIndex = 30; VlanID = 0; Status = 'Up' }
}

# --- the preflight: one case for each way an external switch could cut the host off. Each refuses before anything is armed or changed.
Case 'external create: a teamed adapter is refused, with nothing made' 'standin' {
    Use-NwHost @{ team = @('Intel Spare NIC') }
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'teamed adapter' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'nic_teamed'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}
Case 'external set: a switch-embedded team is refused, even for a rename' 'standin' {
    Use-NwHost
    try {
        $ext = New-NwExternal 'team'
        $ext.EmbeddedTeamingEnabled = $true
        Assert-NwRefused 'teamed switch' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ newName = (New-HvName 'x') })) 'nic_teamed'
        Check 'its name is as it was' ([string](Get-NwSwitches (Get-NwId $ext))[0].Name) ([string]$ext.Name)
    } finally { Remove-NwHost }
}
Case 'external create: a VLAN on the adapter is refused, with nothing made' 'standin' {
    Use-NwHost
    try {
        $global:NwHost.nics[0].VlanID = 12
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'VLAN' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'management_vlan'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}
Case 'external set: a VLAN on the host adapter of the switch is refused when its adapter moves' 'standin' {
    Use-NwHost
    try {
        $ext = New-NwExternal 'vlan'
        $global:NwHost.vnics = @(New-NwHostNic ([string]$ext.Name))
        $null = Hyper-V\Add-StandInMgmtAdapter $ext ([string]$ext.Name) 'Access'
        Assert-NwRefused 'host adapter on a VLAN' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwSpareGuid + '}') })) 'management_vlan'
        Check 'still bound as it was' ([string](Get-NwSwitches (Get-NwId $ext))[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
    } finally { Hyper-V\Clear-StandInMgmtAdapters; Remove-NwHost }
}
Case 'external create: an address from DHCP is refused, with nothing made' 'standin' {
    Use-NwHost
    try {
        $global:NwHost.ips = @([pscustomobject]@{ InterfaceIndex = 12; IPAddress = '192.0.2.50'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; SuffixOrigin = 'Dhcp' })
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'DHCP address' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'management_dhcp'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}
Case 'external create: a host that reaches EasyRMM over the adapter is refused, with nothing made' 'standin' {
    Use-NwHost @{ routeIf = 12 }
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'reached over the adapter' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'reached_over_nic'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}
Case 'external set and remove: a host that reaches EasyRMM over the switch it moves is refused, with the switch as it was' 'standin' {
    Use-NwHost @{ routeIf = 30 }
    try {
        $ext = New-NwExternal 'over'
        $global:NwHost.vnics = @(New-NwHostNic ([string]$ext.Name))
        $null = Hyper-V\Add-StandInMgmtAdapter $ext ([string]$ext.Name)
        $id = Get-NwId $ext
        Assert-NwRefused 'rebind the switch it is reached over' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwSpareGuid + '}') })) 'reached_over_nic'
        Assert-NwRefused 'remove the switch it is reached over' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $ext)) 'reached_over_nic'
        Assert-NwRefused 'let go of the adapter' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ switchType = 'internal' })) 'reached_over_nic'
        Check 'still there' (Get-NwSwitchCount $id) 1
        Check 'still external' ([string](Get-NwSwitches $id)[0].SwitchType) 'External'
        Check 'still bound' ([string](Get-NwSwitches $id)[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
    } finally { Hyper-V\Clear-StandInMgmtAdapters; Remove-NwHost }
}
Case 'external create, set and remove: a cluster node is refused, with nothing changed' 'standin' {
    Use-NwHost @{ cluster = $true }
    try {
        $ext = New-NwExternal 'cl'
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'create' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'clustered_host'
        Assert-NwRefused 'set (even a rename)' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ newName = (New-HvName 'y') })) 'clustered_host'
        Assert-NwRefused 'remove' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $ext)) 'clustered_host'
        Check-True 'nothing was made or removed' (Test-NwUnchanged $n)
        Check 'its name is as it was' ([string](Get-NwSwitches (Get-NwId $ext))[0].Name) ([string]$ext.Name)
    } finally { Remove-NwHost }
}
Case 'external set: a switch that is not shared with the host is refused when its adapter moves' 'standin' {
    Use-NwHost
    try {
        $ext = New-NwExternal 'noshare' $false
        Assert-NwRefused 'not shared' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwSpareGuid + '}') })) 'management_os_off'
    } finally { Remove-NwHost }
}
Case 'external create: a computer that cannot say how it reaches EasyRMM is not changed' 'standin' {
    Use-NwHost @{ agent = $false }
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'no proof of the route' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'reach_unknown'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}

# --- fault injection (critic round): the guard never fails open
Case 'external set and remove: a renamed vEthernet adapter is found by its device, so the host is not cut off' 'standin' {
    Use-NwHost @{ routeIf = 30 }
    try {
        $ext = New-NwExternal 'renamed'
        $dev = '00000000-0000-0000-0000-0000000000aa'
        # the host adapter is called one thing to Hyper-V and another to Windows: only its GUID says they are the same
        $global:NwHost.vnics = @([pscustomobject]@{ Name = 'Management LAN'; InterfaceDescription = 'Hyper-V Virtual Ethernet Adapter'; InterfaceGuid = ('{' + $dev + '}'); ifIndex = 30; VlanID = 0; Status = 'Up' })
        $null = Hyper-V\Add-StandInMgmtAdapter $ext 'mgmt' 'Untagged' $dev
        $id = Get-NwId $ext
        Assert-NwRefused 'remove a switch whose vEthernet was renamed' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $ext)) 'reached_over_nic'
        Assert-NwRefused 'rebind it' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwSpareGuid + '}') })) 'reached_over_nic'
        Assert-NwRefused 'convert it' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ switchType = 'internal' })) 'reached_over_nic'
        Check 'still there' (Get-NwSwitchCount $id) 1
    } finally { Hyper-V\Clear-StandInMgmtAdapters; Remove-NwHost }
}
Case 'external set and remove: a host adapter that cannot be found is refused, never skipped' 'standin' {
    Use-NwHost @{ routeIf = 99 }
    try {
        $ext = New-NwExternal 'lost'
        # no Windows adapter has this device or this name
        $null = Hyper-V\Add-StandInMgmtAdapter $ext 'ghost' 'Untagged' '00000000-0000-0000-0000-0000000000bb'
        $id = Get-NwId $ext
        Assert-NwRefused 'remove' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $ext)) 'reach_unknown'
        Assert-NwRefused 'rebind' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwSpareGuid + '}') })) 'reach_unknown'
        Check 'still there' (Get-NwSwitchCount $id) 1
    } finally { Hyper-V\Clear-StandInMgmtAdapters; Remove-NwHost }
}
Case 'external create: a route that cannot be read is refused, not passed' 'standin' {
    Use-NwHost @{ routeIf = $null }
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'the server is connected but no route is read' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'reach_unknown'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
    } finally { Remove-NwHost }
}
Case 'a switch that is gone after the change is armed throws, so the change is put back at once' 'standin' {
    Use-NwHost
    try {
        $sw = New-NwExternal 'vanish'
        $id = Get-NwId $sw
        Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force
        $threw = $false
        try { $null = Get-SettledSwitch $id 'external' 'Intel Old NIC' } catch { $threw = $true }
        Check-True 'Get-SettledSwitch throws and does not end the script' $threw
        $threw = $false
        try { $null = Get-ArmedSwitch $id } catch { $threw = $true }
        Check-True 'Get-ArmedSwitch throws' $threw
        # nothing that ends the script with exit code 0 is on the path of the code that runs after arming
        foreach ($f in 'switch_external_set', 'switch_external_create', 'switch_external_remove') {
            $text = Get-Content -LiteralPath (Join-Path $nwRepo "server/internal/winmod/hyperv/network/src/$f.body") -Raw
            $after = $text.Substring($text.IndexOf('Open-ExternalChange'))
            $armed = $after.Substring(0, $after.IndexOf('Stop-ExternalFailed'))
            Check-True "$f has no Stop-With or Get-TargetSwitch after arming" ($armed -notmatch 'Stop-With|Get-TargetSwitch|Get-SwitchOrRefuse')
        }
    } finally { Remove-NwHost }
}

# --- the request: the adapter by GUID, a window of 180 to 300 seconds, the switch by ID
Case 'external create: an adapter that is not there, one that is held, and a window outside 180 to 300 are refused' 'standin' {
    Use-NwHost
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'no such adapter' (Invoke-Nw 'switch_external_create' (New-NwExt @{ adapterId = [guid]::NewGuid().ToString() })) 'adapter_missing'
        Assert-NwRefused 'a window of 100 seconds' (Invoke-Nw 'switch_external_create' (New-NwExt @{ windowSeconds = 100 })) 'invalid_params'
        Assert-NwRefused 'a window of 1800 seconds' (Invoke-Nw 'switch_external_create' (New-NwExt @{ windowSeconds = 1800 })) 'invalid_params'
        $held = Hyper-V\New-VMSwitch -Name (New-HvName 'held') -NetAdapterInterfaceDescription 'Intel Spare NIC' -AllowManagementOS $true
        Assert-NwRefused 'the adapter is held' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'adapter_in_use'
        Check-True 'only the held switch is there' (Test-NwUnchanged ($n + 1))
        Check 'the held switch is as it was' ([string](Get-NwSwitches (Get-NwId $held))[0].NetAdapterInterfaceDescription) 'Intel Spare NIC'
    } finally { Remove-NwHost }
}
Case 'external set and remove: only an external switch, and a request that changes something' 'standin' {
    Use-NwHost
    try {
        $plain = New-NwSwitch 'plain' 'Private'
        Assert-NwRefused 'a private switch is changed with the plain action' (Invoke-Nw 'switch_external_set' (New-NwExtOn $plain @{ newName = (New-HvName 'z') })) 'not_external'
        Assert-NwRefused 'a private switch is removed with the plain action' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $plain)) 'not_external'
        $ext = New-NwExternal 'same'
        Assert-NwRefused 'the adapter it already has' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ adapterId = ('{' + $global:NwOldGuid + '}') })) 'nothing_to_change'
        $stale = New-NwExtOn $ext @{ newName = (New-HvName 'q') }
        $stale.switchName = 'a-name-it-has-not'
        Assert-NwRefused 'a stale name' (Invoke-Nw 'switch_external_set' $stale) 'switch_renamed'
    } finally { Remove-NwHost }
}

# --- arming fails closed: nothing is changed unless the way back is armed. A machine policy of AllSigned stops Install-ChangeRevert at its
# first line, before it writes anything, so the case reaches the arming without arming.
Case 'external create, set and remove: when the way back cannot be armed nothing is changed' 'standin' {
    Use-NwHost @{ policy = 'AllSigned' }
    try {
        $n = @(Hyper-V\Get-VMSwitch).Count
        Assert-NwRefused 'create' (Invoke-Nw 'switch_external_create' (New-NwExt)) 'revert_unavailable'
        Check-True 'no switch was made' (Test-NwUnchanged $n)
        # a rename passes the network checks (a DHCP address does not matter to a name), and still needs the way back
        $ext = New-NwExternal 'arm'
        $global:NwHost.ips = @([pscustomobject]@{ InterfaceIndex = 11; IPAddress = '192.0.2.60'; PrefixLength = 24; PrefixOrigin = 'Dhcp'; SuffixOrigin = 'Dhcp' })
        Assert-NwRefused 'a rename' (Invoke-Nw 'switch_external_set' (New-NwExtOn $ext @{ newName = (New-HvName 'arm2') })) 'revert_unavailable'
        Check 'its name is as it was' ([string](Get-NwSwitches (Get-NwId $ext))[0].Name) ([string]$ext.Name)
        Assert-NwRefused 'remove' (Invoke-Nw 'switch_external_remove' (New-NwExtOn $ext)) 'revert_unavailable'
        Check 'the switch is still there' (Get-NwSwitchCount (Get-NwId $ext)) 1
    } finally { Remove-NwHost }
}

# --- the plain actions still refuse an external switch
Case 'the plain switch actions still refuse an external switch and make none' 'standin' {
    Use-NwHost
    try {
        $ext = New-NwExternal 'plain'
        $id = Get-NwId $ext
        Assert-NwRefused 'switch_set' (Invoke-Nw 'switch_set' @{ switchId = $id; switchName = [string]$ext.Name; notes = 'x' }) 'external_type_change'
        Assert-NwRefused 'switch_remove' (Invoke-Nw 'switch_remove' @{ switchId = $id; switchName = [string]$ext.Name }) 'external_switch'
        Assert-NwRefused 'switch_create' (Invoke-Nw 'switch_create' @{ name = (New-HvName 'e'); switchType = 'external' }) 'invalid_params'
        Check 'still external and bound' ([string](Get-NwSwitches $id)[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
    } finally { Remove-NwHost }
}

# --- the way back (Restore-ChangeState, what the SYSTEM task runs) on a saved record read from JSON, as the host's registry holds it
function New-NwRecord($Saved) {
    $json = ConvertTo-Json -InputObject ([ordered]@{ revert = [ordered]@{ saved = $Saved } }) -Depth 10 -Compress
    return (ConvertFrom-Json -InputObject $json)
}
function New-NwNicRecord([string]$Guid, [string]$Desc) { return [ordered]@{ guid = $Guid; desc = $Desc; free = $true; ip = [ordered]@{ addresses = @(); gateway = ''; dns = @() } } }
function New-NwBefore($Sw, [string]$Type = 'external', [string]$Desc = 'Intel Old NIC') {
    return [ordered]@{ id = (Get-NwId $Sw); name = [string]$Sw.Name; type = $Type; nicDesc = $Desc; allowManagementOS = $true; notes = '' }
}

Case 'the way back of a create removes the switch it made, found by its ID' 'standin' {
    Use-NwHost
    try {
        $sw = Hyper-V\New-VMSwitch -Name (New-HvName 'made') -NetAdapterInterfaceDescription 'Intel Spare NIC' -AllowManagementOS $true
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'create'; existingIds = @(); createdId = (Get-NwId $sw); newName = [string]$sw.Name; nics = @(New-NwNicRecord $global:NwSpareGuid 'Intel Spare NIC'); switch = $null })
        $r = Restore-ChangeState $e
        Check 'the restore says it is right' $r.ok $true
        Check 'the switch is gone' (Get-NwSwitchCount (Get-NwId $sw)) 0
    } finally { Remove-NwHost }
}
Case 'the way back of a create finds a switch the script was cut before it recorded, by the adapter and by the name' 'standin' {
    Use-NwHost
    try {
        $keep = New-NwExternal 'before'
        $made = Hyper-V\New-VMSwitch -Name (New-HvName 'cut') -NetAdapterInterfaceDescription 'Intel Spare NIC' -AllowManagementOS $true
        $named = Hyper-V\New-VMSwitch -Name 'cut-by-name' -SwitchType Private
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'create'; existingIds = @((Get-NwId $keep)); createdId = ''; newName = 'cut-by-name'; nics = @(New-NwNicRecord $global:NwSpareGuid 'Intel Spare NIC'); switch = $null })
        $r = Restore-ChangeState $e
        Check 'the restore says it is right' $r.ok $true
        Check 'the one on the adapter is gone' (Get-NwSwitchCount (Get-NwId $made)) 0
        Check 'the one with the new name is gone' (Get-NwSwitchCount (Get-NwId $named)) 0
        Check 'the switch that was there before is not touched' (Get-NwSwitchCount (Get-NwId $keep)) 1
    } finally { Remove-NwHost }
}
Case 'the way back of a removal makes the switch again, on its adapter, with its name and notes' 'standin' {
    Use-NwHost
    try {
        $gone = New-NwExternal 'gone'
        $before = New-NwBefore $gone
        $before.notes = 'lan'
        $name = [string]$gone.Name
        Hyper-V\Remove-VMSwitch -VMSwitch $gone -Force
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'remove'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $global:NwOldGuid 'Intel Old NIC'); switch = $before; hostIp = $null })
        $r = Restore-ChangeState $e
        Check 'the restore says it is right' $r.ok $true
        $now = @(Hyper-V\Get-VMSwitch | Where-Object { $_.Name -ceq $name })
        Check 'made again' $now.Count 1
        Check 'external' ([string]$now[0].SwitchType) 'External'
        Check 'on its adapter' ([string]$now[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
        Check 'shared with the host' ([bool]$now[0].AllowManagementOS) $true
        Check 'with its notes' ([string]$now[0].Notes) 'lan'
        # a second run of the way back finds it right and changes nothing
        $r = Restore-ChangeState $e
        Check 'a second restore says it is right' $r.ok $true
        Check 'still one' (@(Hyper-V\Get-VMSwitch | Where-Object { $_.Name -ceq $name }).Count) 1
    } finally { Remove-NwHost }
}
Case 'the way back of a change puts the adapter, the name and the notes back, and finds a half-bound switch' 'standin' {
    Use-NwHost
    try {
        $sw = New-NwExternal 'orig'
        $before = New-NwBefore $sw
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'set'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $global:NwOldGuid 'Intel Old NIC'); switch = $before; hostIp = $null })
        # the change: another adapter, a new name, notes
        Hyper-V\Set-VMSwitch -VMSwitch $sw -NetAdapterInterfaceDescription 'Intel Spare NIC' -Notes 'changed'
        Hyper-V\Rename-VMSwitch -VMSwitch $sw -NewName (New-HvName 'renamed')
        $r = Restore-ChangeState $e
        Check 'the restore says it is right' $r.ok $true
        $now = Get-NwSwitches $before.id
        Check 'its name' ([string]$now[0].Name) $before.name
        Check 'its adapter' ([string]$now[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
        Check 'its notes' ([string]$now[0].Notes) ''
        # half bound: external, and no adapter
        $now[0].NetAdapterInterfaceDescription = ''
        $now[0].NetAdapterInterfaceDescriptions = @()
        $r = Restore-ChangeState $e
        Check 'the half-bound restore says it is right' $r.ok $true
        Check 'bound again' ([string](Get-NwSwitches $before.id)[0].NetAdapterInterfaceDescription) 'Intel Old NIC'
    } finally { Remove-NwHost }
}
Case 'the way back of a conversion lets the adapter go' 'standin' {
    Use-NwHost
    try {
        $sw = New-NwSwitch 'conv' 'Internal'
        $before = New-NwBefore $sw 'internal' ''
        $before.allowManagementOS = $false
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'set'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $global:NwSpareGuid 'Intel Spare NIC'); switch = $before; hostIp = $null })
        Hyper-V\Set-VMSwitch -VMSwitch $sw -NetAdapterInterfaceDescription 'Intel Spare NIC' -AllowManagementOS $true
        $r = Restore-ChangeState $e
        Check 'the restore says it is right' $r.ok $true
        Check 'internal again' ([string](Get-NwSwitches $before.id)[0].SwitchType) 'Internal'
        Check 'the adapter is free' (@(Get-SwitchesOnNic 'Intel Spare NIC').Count) 0
    } finally { Remove-NwHost }
}
Case 'the way back says so when it cannot put things back' 'standin' {
    Use-NwHost
    try {
        $sw = New-NwSwitch 'lost' 'Private'
        $before = New-NwBefore $sw 'private' ''
        Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'set'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(); switch = $before; hostIp = $null })
        $r = Restore-ChangeState $e
        Check 'the restore does not claim success' $r.ok $false
        Check-True 'and says what failed' (@($r.errors).Count -gt 0)
    } finally { Remove-NwHost }
}

Case 'the way back is made again within its own run until it is right (the task does not come back)' 'standin' {
    Use-NwHost
    try {
        $gone = New-NwExternal 'retry'
        $before = New-NwBefore $gone
        $dev = '00000000-0000-0000-0000-0000000000cc'
        Hyper-V\Remove-VMSwitch -VMSwitch $gone -Force
        $hostIps = @([ordered]@{ name = 'Management LAN'; deviceId = $dev; ip = [ordered]@{ addresses = @(); gateway = ''; dns = @() } })
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'remove'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $global:NwOldGuid 'Intel Old NIC'); switch = $before; hostIps = $hostIps })
        # the host adapter is not there on the first pass (the switch is still binding) and is there by the second: the pause between them
        # is where it appears
        $global:NwSlept = 0
        $global:NwDev = $dev
        function global:Start-Sleep {
            param($Seconds, $Milliseconds)
            if ($Seconds) {
                $global:NwSlept++
                $global:NwHost.vnics = @([pscustomobject]@{ Name = 'vEthernet (Management LAN)'; InterfaceDescription = 'Hyper-V Virtual Ethernet Adapter'; InterfaceGuid = ('{' + $global:NwDev + '}'); ifIndex = 31; VlanID = 0; Status = 'Up' })
            }
        }
        try {
            $r = Invoke-ExternalRestore $e 30 1
        } finally { Remove-Item -LiteralPath 'function:\Start-Sleep' -ErrorAction SilentlyContinue }
        Check 'the restore says it is right on the second pass' $r.ok $true
        Check 'it waited once and tried again' $global:NwSlept 1
        # it does not go on for ever: a restore that never gets there stops at its bound and says what failed
        $global:NwHost.vnics = @()
        $t0 = [datetime]::UtcNow
        $r = Invoke-ExternalRestore $e 2 1
        Check 'a restore that never gets there says so' $r.ok $false
        Check-True 'and stops at its bound' (([datetime]::UtcNow - $t0).TotalSeconds -lt 10)
    } finally { Remove-NwHost }
}
Case 'the way back never takes over a switch that is not the one that was changed' 'standin' {
    Use-NwHost
    try {
        $mine = New-NwExternal 'mine'
        $before = New-NwBefore $mine
        Hyper-V\Remove-VMSwitch -VMSwitch $mine -Force
        # somebody else made a switch on the adapter meanwhile
        $foreign = Hyper-V\New-VMSwitch -Name (New-HvName 'foreign') -NetAdapterInterfaceDescription 'Intel Old NIC' -AllowManagementOS $true
        $e = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'remove'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $global:NwOldGuid 'Intel Old NIC'); switch = $before; hostIps = @() })
        $r = Restore-ExternalOnce $e
        Check 'the restore does not claim success' $r.ok $false
        Check 'the other switch is not renamed' ([string](Get-NwSwitches (Get-NwId $foreign))[0].Name) ([string]$foreign.Name)
        Check 'the other switch is not removed' (Get-NwSwitchCount (Get-NwId $foreign)) 1
        # a create that recorded its ID removes that switch and no other
        $made = Hyper-V\New-VMSwitch -Name (New-HvName 'made2') -NetAdapterInterfaceDescription 'Intel Spare NIC' -AllowManagementOS $true
        $other = Hyper-V\New-VMSwitch -Name (New-HvName 'other') -SwitchType Private
        $c = New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'create'; existingIds = @(); createdId = (Get-NwId $made); newName = [string]$other.Name; nics = @(New-NwNicRecord $global:NwSpareGuid 'Intel Spare NIC'); switch = $null })
        $null = Restore-ExternalOnce $c
        Check 'the recorded switch is gone' (Get-NwSwitchCount (Get-NwId $made)) 0
        Check 'a switch that only has the new name is kept' (Get-NwSwitchCount (Get-NwId $other)) 1
    } finally { Remove-NwHost }
}

# --- the dry run: the switch, the adapters and the server must all be there now
Case 'the dry run is true only when the switch, the adapters and the server are all reachable' 'standin' {
    Use-NwHost
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $peer = '127.0.0.1:' + [string]$port
    try {
        $sw = New-NwExternal 'probe'
        $before = New-NwBefore $sw
        $make = { param($peers, $guid) New-NwRecord ([ordered]@{ kind = 'external_switch'; action = 'set'; existingIds = @($before.id); createdId = ''; newName = ''; nics = @(New-NwNicRecord $guid 'Intel Old NIC'); switch = $before; peers = @($peers) }) }
        Check 'everything there' (Test-ChangeProbe (& $make @($peer) $global:NwOldGuid)) $true
        Check 'an adapter that is gone' (Test-ChangeProbe (& $make @($peer) ([guid]::NewGuid().ToString()))) $false
        Check 'no server address' (Test-ChangeProbe (& $make @() $global:NwOldGuid)) $false
        $listener.Stop()
        Check 'a server that does not answer' (Test-ChangeProbe (& $make @($peer) $global:NwOldGuid)) $false
        Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force
        Check 'a switch that is gone' (Test-ChangeProbe (& $make @($peer) $global:NwOldGuid)) $false
    } finally { $listener.Stop(); Remove-NwHost }
}
