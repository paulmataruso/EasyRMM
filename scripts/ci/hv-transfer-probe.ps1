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
            if ([int]$j.JobState -ne 7) {
                try {
                    $e = Invoke-CimMethod -InputObject $j -MethodName GetErrorEx -ErrorAction Stop
                    foreach ($t in @($e.Errors)) { Say ('  GetErrorEx: ' + ($t -replace "\s+", ' ')) }
                } catch { Say ('  GetErrorEx failed: ' + $_.Exception.Message) }
            }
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
function New-ExportSettings([hashtable]$Props) {
    $base = @{ CopySnapshotConfiguration = [byte]1; CopyVmRuntimeInformation = $true; CopyVmStorage = $true; CreateVmExportSubdirectory = $true; CaptureLiveState = [byte]0 }
    foreach ($k in $Props.Keys) { $base[$k] = $Props[$k] }
    $sd = New-CimInstance -ClientOnly -Namespace $ns -ClassName Msvm_VirtualSystemExportSettingData -Property $base
    return (ConvertTo-CimText $sd)
}
function Export-Vm([string]$VmId, [string]$Dir, [hashtable]$Props, [string]$Label) {
    $null = New-Item -ItemType Directory -Force -Path $Dir
    $sys = Get-Sys $VmId
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ExportSystemDefinition -Arguments @{ ComputerSystem = $sys; ExportDirectory = $Dir; ExportSettingData = (New-ExportSettings $Props) } -ErrorAction Stop
    $ok = Wait-Ret $r "export $Label"
    Show-Tree $Dir
    return $ok
}

try {
    Say (Get-CimInstance Win32_OperatingSystem).Caption
    $sw = Hyper-V\New-VMSwitch -Name 'hvt-sw' -SwitchType Private
    $vmDir = Join-Path $root 'vm'
    $null = New-Item -ItemType Directory -Force -Path $vmDir
    $vm = Hyper-V\New-VM -Name 'hvt-vm' -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $vmDir
    $vhd = Join-Path $vmDir 'hvt-vm\disk.vhdx'
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $vhd)
    $null = Hyper-V\New-VHD -Path $vhd -SizeBytes 64MB -Dynamic
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $vhd
    Hyper-V\Get-VMNetworkAdapter -VM $vm | Hyper-V\Connect-VMNetworkAdapter -VMSwitch $sw
    Hyper-V\Set-VM -VM $vm -CheckpointType Standard
    $cp = Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'cp1' -Passthru
    $vmId = [string]$vm.Id
    Say "VM $vmId checkpoint $($cp.Id)"

    # 1. export, off VM
    $e1 = Join-Path $root 'e1'
    $null = Export-Vm $vmId $e1 @{} 'vm off'
    # 2. checkpoint export, three forms of the reference
    $cps = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemSettingData | Where-Object { $_.VirtualSystemType -eq 'Microsoft:Hyper-V:Snapshot:Realized' -and ([string]$_.InstanceID).ToLowerInvariant() -eq ('microsoft:' + ([string]$cp.Id).ToLowerInvariant()) })
    Say "checkpoint settings found: $($cps.Count)"
    $host1 = [Environment]::MachineName
    $pathFull = '\\' + $host1 + '\' + $ns + ':Msvm_VirtualSystemSettingData.InstanceID="' + [string]$cps[0].InstanceID + '"'
    $forms = @{ full = $pathFull; instance = [string]$cps[0].InstanceID; rel = 'Msvm_VirtualSystemSettingData.InstanceID="' + [string]$cps[0].InstanceID + '"' }
    foreach ($k in $forms.Keys) {
        $d = Join-Path $root ('ec-' + $k)
        Say "-- checkpoint export form $k : $($forms[$k])"
        $null = Export-Vm $vmId $d @{ CopySnapshotConfiguration = [byte]2; SnapshotVirtualSystem = $forms[$k] } ("checkpoint $k")
    }
    # 3. running VM
    Hyper-V\Start-VM -VM $vm
    foreach ($c in 0, 1, 2, 3, 4) {
        $d = Join-Path $root ('er-' + $c)
        Say "-- running export CaptureLiveState $c"
        $null = Export-Vm $vmId $d @{ CaptureLiveState = [byte]$c } ("running capture $c")
        Say ("   state after: " + (Hyper-V\Get-VM -Id $vm.Id).State)
    }
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
    # 4. exporting into an existing folder with the same VM name
    Say '-- again into e1'
    $null = Export-Vm $vmId $e1 @{} 'vm off again'

    # 5. remove the VM and the switch, then check import
    Hyper-V\Get-VMSnapshot -VM $vm | Hyper-V\Remove-VMSnapshot
    Start-Sleep -Seconds 3
    Hyper-V\Remove-VM -VM $vm -Force
    Hyper-V\Remove-VMSwitch -VMSwitch $sw -Force
    $vmcx = @(Get-ChildItem -LiteralPath (Join-Path $e1 'hvt-vm\Virtual Machines') -Filter *.vmcx)[0]
    Say "vmcx: $($vmcx.FullName)"
    $snapDir = Join-Path $e1 'hvt-vm\Snapshots'
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $vmcx.FullName; SnapshotFolder = $snapDir; GenerateNewSystemIdentifier = $false } -ErrorAction Stop
    $okImp = Wait-Ret $r 'import (register)'
    Say ("  ImportedSystem: " + [string]$r.ImportedSystem.Name)
    $planned = Get-Sys $vmId 'Msvm_PlannedComputerSystem'
    Say "  planned system found by id: $($null -ne $planned)"
    $all = @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem)
    Say "  planned count: $($all.Count)"
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $okVal = Wait-Ret $r 'validate'
    # The planned VM's setting data and adapters
    $vssd = @(Get-CimAssociatedInstance -InputObject $planned -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)
    Say "  planned vssd count $($vssd.Count)"
    foreach ($s in $vssd) { Say ('   vssd ' + $s.InstanceID + ' type ' + $s.VirtualSystemType) }
    $vs = @($vssd | Where-Object { $_.VirtualSystemType -eq 'Microsoft:Hyper-V:System:Planned' })
    if ($vs.Count -eq 0) { $vs = @($vssd) }
    $allocs = @(Get-CimAssociatedInstance -InputObject $vs[0] -Association Msvm_VirtualSystemSettingDataComponent)
    foreach ($a in $allocs) {
        $cn = [string]$a.CimClass.CimClassName
        if ($cn -in 'Msvm_EthernetPortAllocationSettingData', 'Msvm_StorageAllocationSettingData') {
            Say ("   {0}: Parent='{1}' HostResource='{2}' Connection='{3}' sub={4}" -f $cn, $a.Parent, (@($a.HostResource) -join ';'), $(if ($a.PSObject.Properties['Connection']) { @($a.Connection) -join ';' } else { '' }), $a.ResourceSubType)
        }
    }
    # destroy
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName DestroySystem -Arguments @{ AffectedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'destroy planned'
    Say ("  planned after destroy: " + @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem).Count)

    # 6. recreate switch, import + realize, keep id
    $sw2 = Hyper-V\New-VMSwitch -Name 'hvt-sw' -SwitchType Private
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $vmcx.FullName; SnapshotFolder = $snapDir; GenerateNewSystemIdentifier = $false } -ErrorAction Stop
    $null = Wait-Ret $r 'import 2'
    $planned = Get-Sys $vmId 'Msvm_PlannedComputerSystem'
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ValidatePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'validate 2'
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName RealizePlannedSystem -Arguments @{ PlannedSystem = $planned } -ErrorAction Stop
    $null = Wait-Ret $r 'realize'
    $back = @(Hyper-V\Get-VM -Id $vmId -ErrorAction SilentlyContinue)
    Say "  VM back with the same id: $($back.Count) ; snapshots: $(@(Hyper-V\Get-VMSnapshot -VM $back[0]).Count)"

    # 7. new id import in place while the source exists
    $r = Invoke-CimMethod -InputObject (Svc) -MethodName ImportSystemDefinition -Arguments @{ SystemDefinitionFile = $vmcx.FullName; SnapshotFolder = $snapDir; GenerateNewSystemIdentifier = $true } -ErrorAction Stop
    $okNew = Wait-Ret $r 'import newId'
    Say ("  ImportedSystem: " + [string]$r.ImportedSystem.Name)
    foreach ($ps in @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem)) { Say ("  planned: {0} {1}" -f $ps.Name, $ps.ElementName) }
    foreach ($ps in @(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem)) {
        $r = Invoke-CimMethod -InputObject (Svc) -MethodName DestroySystem -Arguments @{ AffectedSystem = $ps } -ErrorAction Stop
        $null = Wait-Ret $r 'destroy planned (cleanup)'
    }

    # 8. storage move
    $dest = Join-Path $root 'moved'
    $null = New-Item -ItemType Directory -Force -Path $dest
    $target = $back[0]
    $sys = Get-Sys $vmId
    $ms = New-CimInstance -ClientOnly -Namespace $ns -ClassName Msvm_VirtualSystemMigrationSettingData -Property @{ MigrationType = [uint16]32769; TransportType = [uint16]5 }
    # the new resource settings: each disk to the destination
    $vssdReal = @(Get-CimAssociatedInstance -InputObject $sys -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
    Say ("  real vssd: {0} {1}; path {2}" -f $vssdReal.InstanceID, $vssdReal.VirtualSystemType, $vssdReal.ConfigurationDataRoot)
    $disks = @(Get-CimAssociatedInstance -InputObject $vssdReal -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData | Where-Object { $_.ResourceSubType -eq 'Microsoft:Hyper-V:Virtual Hard Disk' })
    Say "  disks: $($disks.Count)"
    $newRes = @()
    foreach ($d in $disks) {
        $old = @($d.HostResource)[0]
        Say "  disk $old"
        $d.HostResource = @((Join-Path $dest ('Virtual Hard Disks\' + (Split-Path $old -Leaf))))
        $newRes += (ConvertTo-CimText $d)
    }
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dest 'Virtual Hard Disks')
    $mig = @(Get-CimInstance -Namespace $ns -ClassName Msvm_VirtualSystemMigrationService)[0]
    $vssdNew = $vssdReal.PSObject.Copy()
    try {
        $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments @{ ComputerSystem = $sys; DestinationHost = [Environment]::MachineName; MigrationSettingData = (ConvertTo-CimText $ms); NewResourceSettingData = $newRes } -ErrorAction Stop
        $okMove = Wait-Ret $r 'move (disks only)'
    } catch { Say ('move failed: ' + $_.Exception.Message) }
    Show-Tree $dest
    Say ("disk now: " + (@(Hyper-V\Get-VM -Id $vmId).HardDrives | ForEach-Object { $_.Path }) -join ';')

    # 9. move with the VM's own folder too (NewSystemSettingData)
    $dest2 = Join-Path $root 'moved2'
    $null = New-Item -ItemType Directory -Force -Path $dest2
    $vssd2 = @(Get-CimAssociatedInstance -InputObject (Get-Sys $vmId) -Association Msvm_SettingsDefineState -ResultClassName Msvm_VirtualSystemSettingData)[0]
    $vssd2.ConfigurationDataRoot = $dest2
    $vssd2.SnapshotDataRoot = $dest2
    $vssd2.SwapFileDataRoot = $dest2
    $vssd2.LogDataRoot = $dest2
    $disks = @(Get-CimAssociatedInstance -InputObject $vssd2 -Association Msvm_VirtualSystemSettingDataComponent -ResultClassName Msvm_StorageAllocationSettingData | Where-Object { $_.ResourceSubType -eq 'Microsoft:Hyper-V:Virtual Hard Disk' })
    $newRes = @()
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dest2 'Virtual Hard Disks')
    foreach ($d in $disks) { $old = @($d.HostResource)[0]; $d.HostResource = @((Join-Path $dest2 ('Virtual Hard Disks\' + (Split-Path $old -Leaf)))); $newRes += (ConvertTo-CimText $d) }
    try {
        $r = Invoke-CimMethod -InputObject $mig -MethodName MigrateVirtualSystemToHost -Arguments @{ ComputerSystem = (Get-Sys $vmId); DestinationHost = [Environment]::MachineName; MigrationSettingData = (ConvertTo-CimText $ms); NewSystemSettingData = (ConvertTo-CimText $vssd2); NewResourceSettingData = $newRes } -ErrorAction Stop
        $null = Wait-Ret $r 'move (everything)'
    } catch { Say ('move 2 failed: ' + $_.Exception.Message) }
    Show-Tree $dest2
    $now = Hyper-V\Get-VM -Id $vmId
    Say ("VM path now: " + $now.Path + " ; disks: " + ((@($now.HardDrives) | ForEach-Object { $_.Path }) -join ';'))
} catch {
    Say ('PROBE FAILED: ' + $_.Exception.Message)
    Say $_.ScriptStackTrace
} finally {
    foreach ($v in @(Hyper-V\Get-VM -Name 'hvt-*' -ErrorAction SilentlyContinue)) { Hyper-V\Stop-VM -VM $v -TurnOff -Force -ErrorAction SilentlyContinue; Hyper-V\Remove-VM -VM $v -Force -ErrorAction SilentlyContinue }
}
