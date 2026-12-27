# Stand-ins of the pairs (ADR-0115 section 1.2, W3-1b): two Hyper-V hosts modeled in one process. The model keeps one table of VMs
# ($script:Vms); each VM belongs to a host (its StandInHost; a VM without one belongs to '', the single host every other case uses).
# Set-StandInHost picks the host the cmdlets answer for, so Get-VM on host B does not see A's VMs, and Move-StandInVm hands a VM to another
# host (what a migration does at its switch-over). Planned VMs and migration jobs are modeled, per host, for the CIM classes the pair's
# helpers read (Msvm_PlannedComputerSystem, Msvm_MigrationJob, and the VMs' Msvm_ComputerSystem and realized settings with their
# configuration root, W3-3a). With the host '' everything is as before.
# Dot-sourced inside the stand-in module (see standins.ps1); the harness's Use-HvModelHost gives each modeled host its own journal.
$script:StandInHost = ''
$script:StandInPlanned = New-Object System.Collections.ArrayList
$script:StandInMigrationJobs = New-Object System.Collections.ArrayList
$script:StandInGetVm = ${function:Get-VM}
$script:StandInNewVm = ${function:New-VM}
$script:StandInGetCim = ${function:Get-CimInstance}

# Back to the single host: the modeled hosts' VMs go with them, so no later case meets them in the VM table.
function Reset-StandInHosts {
    $keep = New-Object System.Collections.ArrayList
    foreach ($v in $script:Vms) { if ((Get-StandInVmHost $v) -eq '') { $null = $keep.Add($v) } }
    $script:Vms = $keep
    $script:StandInHost = ''
    $script:StandInPlanned = New-Object System.Collections.ArrayList
    $script:StandInMigrationJobs = New-Object System.Collections.ArrayList
}
function Set-StandInHost([string]$Name) { $script:StandInHost = $Name }
function Get-StandInHost { return $script:StandInHost }
function Get-StandInVmHost($Vm) {
    $p = $Vm.PSObject.Properties['StandInHost']
    if ($null -eq $p) { return '' }
    return [string]$p.Value
}
# Hands the VM to another host, its files now under Path: the switch-over of a migration.
function Move-StandInVm($VM, [string]$ToHost, [string]$Path) {
    $v = @($script:Vms | Where-Object { $_.Id -eq $VM.Id })
    if ($v.Count -ne 1) { throw 'the virtual machine is not in the model' }
    Add-Member -InputObject $v[0] -NotePropertyName StandInHost -NotePropertyValue $ToHost -Force
    if ($Path) { $v[0].Path = $Path; $v[0].SnapshotFileLocation = $Path }
}
# A VM Hyper-V is bringing in on a host (a planned computer system, by the VM's ID).
function Add-StandInPlanned([guid]$Id, [string]$OnHost) {
    $null = $script:StandInPlanned.Add([pscustomobject]@{ Name = $Id.ToString().ToUpperInvariant(); OnHost = $OnHost })
}
function Remove-StandInPlanned([guid]$Id) {
    $name = $Id.ToString().ToUpperInvariant()
    $keep = New-Object System.Collections.ArrayList
    foreach ($p in $script:StandInPlanned) { if ($p.Name -ne $name) { $null = $keep.Add($p) } }
    $script:StandInPlanned = $keep
}
# A migration job of a VM on a host, submitted at that time; returns its InstanceID.
function Add-StandInMigrationJob([guid]$VmId, [datetime]$Submitted, [string]$OnHost, [int]$State = 4) {
    $id = [guid]::NewGuid().ToString().ToUpperInvariant()
    $null = $script:StandInMigrationJobs.Add([pscustomobject]@{ InstanceID = $id; TimeSubmitted = $Submitted.ToLocalTime(); VirtualSystemName = $VmId.ToString().ToUpperInvariant()
            JobState = [uint16]$State; PercentComplete = [uint16]10; ErrorCode = [uint16]0; OnHost = $OnHost })
    return $id
}

function Get-VM {
    [CmdletBinding(DefaultParameterSetName = 'Name')]
    param([Parameter(ParameterSetName = 'Id')][guid[]]$Id, [Parameter(ParameterSetName = 'Name', Position = 0)][string[]]$Name = @('*'))
    $all = $script:Vms
    $mine = New-Object System.Collections.ArrayList
    foreach ($v in $all) { if ((Get-StandInVmHost $v) -eq $script:StandInHost) { $null = $mine.Add($v) } }
    $script:Vms = $mine
    try { & $script:StandInGetVm @PSBoundParameters } finally { $script:Vms = $all }
}
function New-VM {
    [CmdletBinding()]
    param([string]$Name, [int]$Generation = 1, [long]$MemoryStartupBytes = 512MB, [switch]$NoVHD, [string]$VHDPath, [string]$SwitchName, [string]$Path)
    $h = $script:StandInHost
    $script:StandInHost = ''
    try { $vm = & $script:StandInNewVm @PSBoundParameters } finally { $script:StandInHost = $h }
    if ($null -ne $vm -and $h -ne '') { Add-Member -InputObject $vm -NotePropertyName StandInHost -NotePropertyValue $h -Force }
    return $vm
}
function Get-CimInstance {
    [CmdletBinding()]
    param([string]$ClassName, [string]$Namespace, [string]$Filter, [string[]]$Property)
    if ($Namespace -eq 'root\virtualization\v2' -and $ClassName -eq 'Msvm_PlannedComputerSystem') {
        return @($script:StandInPlanned | Where-Object { $_.OnHost -eq $script:StandInHost } | ForEach-Object { [pscustomobject]@{ Name = $_.Name } })
    }
    if ($Namespace -eq 'root\virtualization\v2' -and $ClassName -eq 'Msvm_MigrationJob') {
        return @($script:StandInMigrationJobs | Where-Object { $_.OnHost -eq $script:StandInHost })
    }
    # The VMs of the current host as WMI shows them (hvlib's Get-VmCimNow reads these, not Get-VM, whose objects a long-lived process keeps):
    # a VM Hyper-V is working on (a secondary status) shows 11 and 32774 as on the lab during a move; its configuration root is its folder.
    if ($Namespace -eq 'root\virtualization\v2' -and $ClassName -eq 'Msvm_ComputerSystem') {
        $rows = @()
        foreach ($v in @($script:Vms | Where-Object { (Get-StandInVmHost $_) -eq $script:StandInHost })) {
            $busy = @($v.SecondaryOperationalStatus | Where-Object { $null -ne $_ }).Count -gt 0
            $es = switch ([string]$v.State) { 'Running' { 2 } 'Off' { 3 } 'Saved' { 6 } 'Paused' { 9 } default { 2 } }
            $rows += [pscustomobject]@{ Name = $v.Id.ToString().ToUpperInvariant(); EnabledState = [uint16]$es; OperationalStatus = $(if ($busy) { [uint16[]]@(11, 32774) } else { [uint16[]]@(2) }) }
        }
        return $rows
    }
    if ($Namespace -eq 'root\virtualization\v2' -and $ClassName -eq 'Msvm_VirtualSystemSettingData') {
        $rows = @(& $script:StandInGetCim @PSBoundParameters)
        foreach ($r in $rows) {
            $v = @($script:Vms | Where-Object { $_.Id.ToString().ToUpperInvariant() -eq [string]$r.VirtualSystemIdentifier })
            $root = if ($v.Count -eq 1 -and (Get-StandInVmHost $v[0]) -eq $script:StandInHost) { [string]$v[0].Path } else { '' }
            Add-Member -InputObject $r -NotePropertyName ConfigurationDataRoot -NotePropertyValue $root -Force
        }
        return $rows
    }
    return (& $script:StandInGetCim @PSBoundParameters)
}
