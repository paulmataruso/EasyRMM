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
        Assert-NwRefused 'remove' (Invoke-Nw 'switch_remove' @{ switchId = (Get-NwId $sw); switchName = [string]$sw.Name }) 'clustered_host'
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
