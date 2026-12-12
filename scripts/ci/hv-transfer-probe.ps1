$ErrorActionPreference = 'Continue'
$ns = 'root\virtualization\v2'
$root = Join-Path $env:RUNNER_TEMP 'hvt'
$null = New-Item -ItemType Directory -Force -Path $root
function Say([string]$t) { Write-Host $t }
function Svc { return @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemManagementService)[0] }
function ConvertTo-CimText($Instance) {
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $bytes = $ser.Serialize($Instance, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None)
    return [System.Text.Encoding]::Unicode.GetString($bytes)
}
function Get-Sys([string]$Id, [string]$Class = 'Msvm_ComputerSystem') {
    return @(Get-CimInstance -Namespace $ns -ClassName $Class | Where-Object { ([string]$_.Name).ToLowerInvariant() -eq $Id.ToLowerInvariant() })[0]
}
function Show-Errors($j) {
    try {
        $e = Invoke-CimMethod -InputObject $j -MethodName GetErrorEx -ErrorAction Stop
        foreach ($t in @($e.Errors)) {
            $x = [xml]$t
            $props = @($x.INSTANCE.PROPERTY | ForEach-Object { $_.NAME + '=' + ([string]$_.VALUE) })
            Say ('  GetErrorEx: ' + (($props -join ' | ') -replace "\s+", ' '))
        }
    } catch { Say ('  GetErrorEx failed: ' + $_.Exception.Message) }
}
function Wait-Ret($R, [string]$What) {
    $rv = [int]$R.ReturnValue
    Say "$What -> ReturnValue $rv"
    if ($rv -eq 0) { return $true }
    if ($rv -ne 4096) { return $false }
    $id = [string]$R.Job.InstanceID
    for ($i = 0; $i -lt 240; $i++) {
        $j = @(Get-CimInstance -Namespace $ns -ClassName CIM_ConcreteJob | Where-Object { $_.InstanceID -eq $id })[0]
        if ($null -eq $j) { Say '  job vanished'; return $false }
        if ([int]$j.JobState -ge 7) {
            Say ("  job state {0} error {1} '{2}'" -f $j.JobState, $j.ErrorCode, $j.ErrorDescription)
            if ([int]$j.JobState -ne 7) { Show-Errors $j }
            return ([int]$j.JobState -eq 7)
        }
        Start-Sleep -Milliseconds 500
    }
    Say '  timed out'
    return $false
}
function Show-Tree([string]$Dir) {
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue)) { Say ('    ' + $f.FullName.Substring($Dir.Length) + $(if ($f.PSIsContainer) { '\' } else { ' ' + $f.Length })) }
}
function Show-Planned($planned) {
    $vssd = @(Get-CimAssociatedInstance -InputObject $planned -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
    Say ("   planned vssd {0}; ConfigurationDataRoot {1}; Snapshot {2}" -f $vssd.InstanceID, $vssd.ConfigurationDataRoot, $vssd.SnapshotDataRoot)
    foreach ($a in @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent)) {
        $cn = [string]$a.CimClass.CimClassName
        if ($cn -eq 'Msvm_StorageAllocationSettingData') { Say ("   disk/dvd {0}: {1}" -f $a.ResourceSubType, (@($a.HostResource) -join ';')) }
        if ($cn -eq 'Msvm_EthernetPortAllocationSettingData') { Say ("   nic {0}: switch '{1}' conn '{2}'" -f $a.ElementName, (@($a.HostResource) -join ';'), (@($a.Connection) -join ';')) }
    }
    return $vssd
}
function Destroy-Planned {
    foreach ($ps in @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem)) {
        $r = Invoke-CimMethod -InputObject (Svc) -MethodName DestroySystem -Arguments @{ AffectedSystem = $ps } -ErrorAction Stop
        $null = Wait-Ret $r 'destroy planned'
    }
}
function Import-Def([string]$Vmcx, [string]$Snap, [bool]$NewId, [string]$Label) {
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $Vmcx; SnapshotFolder = $Snap; GenerateNewSystemIdentifier = $NewId } -ErrorAction Stop
    $null = Wait-Ret $r $Label
    return $r.ImportedSystem
}
function Test-Move([string]$Label, $Sys, [string]$DestHost, [hashtable]$MsProps, [string]$Dest, [bool]$WithSystem, [bool]$WithRes) {
    try {
        $ms = New-CimInstance -ClientOnly -Namespace $ns -ClassName Msvm_VirtualSystemMigrationSettingData -Property $MsProps
        $args1 = @{ ComputerSystem = $Sys; DestinationHost = $DestHost; MigrationSettingData = (ConvertTo-CimText $ms) }
        $vssd = @(Get-CimAssociatedInstance -InputObject $Sys -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
        if ($WithSystem) {
            $vssd.ConfigurationDataRoot = $Dest; $vssd.SnapshotDataRoot = $Dest; $vssd.SwapFileDataRoot = $Dest; $vssd.LogDataRoot = $Dest
            $args1.NewSystemSettingData = (ConvertTo-CimText $vssd)
        }
        if ($WithRes) {
            $res = @()
            foreach ($d in @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData | Where-Object { $_.ResourceSubType -eq 'Microsoft:Hyper-V:Virtual Hard Disk' })) {
                $old = @($d.HostResource)[0]
                $d.HostResource = @((Join-Path $Dest ('Virtual Hard Disks\' + (Split-Path $old -Leaf))))
                $res += (ConvertTo-CimText $d)
            }
            $args1.NewResourceSettingData = $res
        }
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $Dest 'Virtual Hard Disks')
        $mig = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemMigrationService)[0]
        $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments $args1 -ErrorAction Stop
        $ok = Wait-Ret $r "move [$Label]"
        return $ok
    } catch { Say ("move [$Label] threw: " + $_.Exception.Message); return $false }
}

try {
    $sw = Hyper-V\New-VMSwitch -Name 'hvt-sw' -SwitchType Private
    $vmDir = Join-Path $root 'vm'
    $null = New-Item -ItemType Directory -Force -Path $vmDir
    $vm = Hyper-V\New-VM -Name 'hvt-vm' -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $vmDir
    $vhd = Join-Path $vmDir 'hvt-vm\disk.vhdx'
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $vhd)
    $null = Hyper-V\New-VHD -Path $vhd -SizeBytes 64MB -Dynamic
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $vhd
    Hyper-V\Get-VMNetworkAdapter -VM $vm | Hyper-V\Connect-VMNetworkAdapter -VMSwitch $sw
    $vmId = [string]$vm.Id
    $svcObj = Svc
    $sys = Get-Sys $vmId
    $e1 = Join-Path $root 'e1'
    $null = New-Item -ItemType Directory -Force -Path $e1
    $sd = New-CimInstance -ClientOnly -Namespace $ns -ClassName Msvm_VirtualSystemExportSettingData -Property @{ CopySnapshotConfiguration = [byte]1; CopyVmRuntimeInformation = $true; CopyVmStorage = $true; CreateVmExportSubdirectory = $true; CaptureLiveState = [byte]0 }
    $r = Invoke-CimMethod -InputObject $svcObj -MethodName ExportSystemDefinition -Arguments @{ ComputerSystem = $sys; ExportDirectory = $e1; ExportSettingData = (ConvertTo-CimText $sd) } -ErrorAction Stop
    $null = Wait-Ret $r 'export'
    $vmcx = @(Get-ChildItem -LiteralPath (Join-Path $e1 'hvt-vm\Virtual Machines') -Filter *.vmcx)[0].FullName
    $snapDir = Join-Path $e1 'hvt-vm\Snapshots'
    Say "snapshots folder exists: $(Test-Path -LiteralPath $snapDir)"

    # --- B. the source still exists: a clone with a new id
    Say '=== newId import, source still there'
    $pl = Import-Def $vmcx $snapDir $true 'import newId (source exists)'
    foreach ($ps in @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem)) { $null = Show-Planned $ps }
    Destroy-Planned

    # --- C. keep id while the source exists
    Say '=== register import, source exists (expect exists/failed)'
    try { $pl = Import-Def $vmcx $snapDir $false 'import register (source exists)' } catch { Say ('threw: ' + $_.Exception.Message) }
    Destroy-Planned

    # --- D. delete the source, then import in place
    Hyper-V\Remove-VM -VM $vm -Force
    Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force
    $null = Remove-Item -LiteralPath (Join-Path $vmDir 'hvt-vm') -Recurse -Force
    Say '=== register import after deleting the source and the switch'
    $pl = Import-Def $vmcx $snapDir $false 'import register'
    $planned = Get-Sys $vmId 'Msvm_PlannedComputerSystem'
    $vssd = Show-Planned $planned
    $disk = @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData)[0]
    $copy = Join-Path $e1 'hvt-vm\Virtual Hard Disks\disk.vhdx'
    Say "copy exists: $(Test-Path -LiteralPath $copy)"
    $disk.HostResource = @($copy)
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-CimText $disk) } -ErrorAction Stop
    $null = Wait-Ret $r 'modify disk (repoint)'
    $null = Show-Planned $planned
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'validate (switch missing)'
    # fix: disconnect the adapter (empty host resource)
    $nic = @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_EthernetPortAllocationSettingData)[0]
    $nic.HostResource = @()
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-CimText $nic) } -ErrorAction Stop
    $null = Wait-Ret $r 'modify nic (disconnect)'
    $null = Show-Planned $planned
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'validate 2'
    # does a disconnected adapter realize?
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName RealizePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $okReal = Wait-Ret $r 'realize with a disconnected adapter'
    if ($okReal) {
        $b0 = Hyper-V\Get-VM -Id $vmId
        Say ("   realized disconnected: adapters {0}; switch '{1}'; connected {2}" -f @(Hyper-V\Get-VMNetworkAdapter -VM $b0).Count, (@(Hyper-V\Get-VMNetworkAdapter -VM $b0)[0]).SwitchName, (@(Hyper-V\Get-VMNetworkAdapter -VM $b0)[0]).Connected)
        Hyper-V\Remove-VM -VM $b0 -Force
        $pl = Import-Def $vmcx $snapDir $false 'import again'
        $planned = Get-Sys $vmId 'Msvm_PlannedComputerSystem'
        $vssd = Show-Planned $planned
        $disk = @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData)[0]
        $disk.HostResource = @($copy)
        $r = Invoke-CimMethod -InputObject (Svc) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-CimText $disk) } -ErrorAction Stop
        $null = Wait-Ret $r 'modify disk again'
    }
    # connect to a new switch
    $sw2 = Hyper-V\New-VMSwitch -Name 'hvt-sw2' -SwitchType Private
    $swCim = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualEthernetSwitch | Where-Object { ([string]$_.Name).ToLowerInvariant() -eq ([string]$sw2.Id).ToLowerInvariant() })[0]
    $swPath = '\\' + [Environment]::MachineName + '\' + $ns + ':Msvm_VirtualEthernetSwitch.CreationClassName="Msvm_VirtualEthernetSwitch",Name="' + [string]$swCim.Name + '"'
    $nic = @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_EthernetPortAllocationSettingData)[0]
    $nic.HostResource = @($swPath)
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ModifyResourceSettings -Arguments @{ ResourceSettings = @(ConvertTo-CimText $nic) } -ErrorAction Stop
    $null = Wait-Ret $r 'modify nic (switch2)'
    $null = Show-Planned $planned
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'validate 3'
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName RealizePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'realize'
    $back = Hyper-V\Get-VM -Id $vmId
    Say ("VM back: path {0}; disks {1}; switch {2}" -f $back.Path, ((@($back.HardDrives) | ForEach-Object { $_.Path }) -join ';'), ((@(Hyper-V\Get-VMNetworkAdapter -VM $back) | ForEach-Object { $_.SwitchName }) -join ';'))

    # --- E. storage move variants
    Say '=== storage move'
    $mvDir = Join-Path $root 'mv'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $mvDir 'hvt-mv')
    $mv = Hyper-V\New-VM -Name 'hvt-mv' -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $mvDir
    $mvd = Join-Path $mvDir 'hvt-mv\disk.vhdx'
    $null = Hyper-V\New-VHD -Path $mvd -SizeBytes 64MB -Dynamic
    Hyper-V\Add-VMHardDiskDrive -VM $mv -Path $mvd
    $vmId = [string]$mv.Id
    $sys = Get-Sys $vmId
    $mig = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemMigrationService)[0]
    $defaults = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemMigrationSettingData)
    Say "default migration setting data instances: $($defaults.Count)"
    foreach ($d in $defaults) { Say ('   ' + $d.InstanceID + ' type ' + $d.MigrationType + ' transport ' + $d.TransportType) }
    $h = [Environment]::MachineName
    $fqdn = [System.Net.Dns]::GetHostEntry('').HostName
    Say "host $h fqdn $fqdn"
    $vssd = @(Get-CimAssociatedInstance -InputObject $sys -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
    Say ("   vssd props: " + ((@($vssd.CimInstanceProperties | ForEach-Object { $_.Name + '=' + $_.Value }) | Where-Object { $_ -match 'Root|Version|Type|Notes|InstanceID' }) -join ' | '))
    $dest = Join-Path $root 'mvdest'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dest 'Virtual Hard Disks')
    $disk = @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData | Where-Object { $_.ResourceSubType -eq 'Microsoft:Hyper-V:Virtual Hard Disk' })[0]
    Say ("   disk props: " + ((@($disk.CimInstanceProperties | ForEach-Object { $_.Name + '=' + (@($_.Value) -join ';') }) | Where-Object { $_ -notmatch '=$' }) -join ' | '))
    $newPath = Join-Path $dest 'Virtual Hard Disks\disk.vhdx'
    function Try-Move([string]$Label, [hashtable]$A) {
        try {
            $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments $A -ErrorAction Stop
            $ok = Wait-Ret $r "move [$Label]"
            return $ok
        } catch { Say ("move [$Label] threw: " + $_.Exception.Message); return $false }
    }
    function Try-Check([string]$Label, [hashtable]$A) {
        try {
            $r = Invoke-CimMethod -InputObject $mig -MethodName CheckVirtualSystemIsMigratableToHost -Arguments $A -ErrorAction Stop
            Say ("check [$Label] -> ReturnValue {0} IsMigratable {1}" -f $r.ReturnValue, $r.IsMigratable)
            foreach ($t in @($r.Errors)) { Say ('   ' + $t) }
        } catch { Say ("check [$Label] threw: " + $_.Exception.Message) }
    }
    $msA = $defaults | Where-Object { $_.MigrationType -eq 32769 } | Select-Object -First 1
    $msText = ConvertTo-CimText $msA
    Say "ms text: $msText"
    $disk.HostResource = @($newPath)
    $resText = ConvertTo-CimText $disk
    # every storage allocation of the VM, only the vhd ones changed
    $allRes = @()
    foreach ($a in @(Get-CimAssociatedInstance -InputObject $vssd -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData)) {
        if ($a.ResourceSubType -eq 'Microsoft:Hyper-V:Virtual Hard Disk') { $a.HostResource = @($newPath) }
        $allRes += (ConvertTo-CimText $a)
        Say ('   storage allocation: ' + $a.ResourceSubType + ' ' + (@($a.HostResource) -join ';'))
    }
    $v1 = $vssd.PSObject.Copy()
    foreach ($n in 'ConfigurationDataRoot', 'SnapshotDataRoot', 'SwapFileDataRoot', 'GuestStateDataRoot') { $v1.$n = $dest }
    $v1Text = ConvertTo-CimText $v1
    $v2 = New-CimInstance -ClientOnly -Namespace $ns -ClassName Msvm_VirtualSystemSettingData -Property @{ InstanceID = [string]$vssd.InstanceID; ConfigurationDataRoot = $dest; SnapshotDataRoot = $dest; SwapFileDataRoot = $dest; GuestStateDataRoot = $dest }
    $v2Text = ConvertTo-CimText $v2
    $combos = @(
        @{ l = 'ms+sys(full)+res(vhd)'; a = @{ NewSystemSettingData = $v1Text; NewResourceSettingData = @($resText) } },
        @{ l = 'ms+sys(min)+res(vhd)'; a = @{ NewSystemSettingData = $v2Text; NewResourceSettingData = @($resText) } },
        @{ l = 'ms+sys(full)+res(all)'; a = @{ NewSystemSettingData = $v1Text; NewResourceSettingData = $allRes } },
        @{ l = 'ms+sys(min)+res(all)'; a = @{ NewSystemSettingData = $v2Text; NewResourceSettingData = $allRes } },
        @{ l = 'ms+res(all)'; a = @{ NewResourceSettingData = $allRes } },
        @{ l = 'ms+sys(min)'; a = @{ NewSystemSettingData = $v2Text } }
    )
    Hyper-V\Start-VM -VM $mv
    $A = @{ ComputerSystem = $sys; MigrationSettingData = $msText; NewSystemSettingData = $v1Text; NewResourceSettingData = @($resText) }
    $ok = Try-Move 'running VM' $A
    Say ("   state after: " + (Hyper-V\Get-VM -Id $vmId).State)
    $vssdNow = @(Get-CimAssociatedInstance -InputObject (Get-Sys $vmId) -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
    Say ("   roots now: config {0} | snap {1} | swap {2} | guest {3} | suspend {4}" -f $vssdNow.ConfigurationDataRoot, $vssdNow.SnapshotDataRoot, $vssdNow.SwapFileDataRoot, $vssdNow.GuestStateDataRoot, $vssdNow.SuspendDataRoot)
    Say '   old folder:'
    Show-Tree (Join-Path $mvDir 'hvt-mv')
    Say ("   Get-VM: path {0} ; config {1} ; snapshot {2}" -f (Hyper-V\Get-VM -Id $vmId).Path, (Hyper-V\Get-VM -Id $vmId).ConfigurationLocation, (Hyper-V\Get-VM -Id $vmId).SnapshotFileLocation)
    Hyper-V\Stop-VM -VM (Hyper-V\Get-VM -Id $vmId) -TurnOff -Force
    Show-Tree $dest
    $now = Hyper-V\Get-VM -Id $vmId
    Say ("   VM path {0}; disks {1}" -f $now.Path, ((@($now.HardDrives) | ForEach-Object { $_.Path }) -join ';'))
} catch {
    Say ('PROBE FAILED: ' + $_.Exception.Message)
    Say $_.ScriptStackTrace
} finally {
    Destroy-Planned
    foreach ($v in @(Hyper-V\Get-VM -Name 'hvt-*' -ErrorAction SilentlyContinue)) { Hyper-V\Stop-VM -VM $v -TurnOff -Force -ErrorAction SilentlyContinue; Hyper-V\Remove-VM -VM $v -Force -ErrorAction SilentlyContinue }
}
