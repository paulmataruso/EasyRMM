# Stand-ins for the Hyper-V PowerShell module and the Hyper-V WMI provider (ADR-0099, section 3.2). Dot-source this file in a
# FRESH PowerShell process that has not loaded the real Hyper-V module, then call Install-HvStandIns.
#
# What it installs:
#  - the enum types the real module declares (Microsoft.HyperV.PowerShell.VMState and 79 more), from enums.txt, which was
#    captured on a real Hyper-V host (Server 2025) by reading the module's own assemblies. The real-backend run of the harness
#    compares every one of them with the real type, so the list cannot drift unnoticed;
#  - a dynamic module named Hyper-V, so a call written Hyper-V\Get-VM (the form every winmod script uses) reaches it;
#  - Get-CimInstance and Invoke-CimMethod proxies: root\virtualization\v2 is answered from the model, everything else goes to
#    the real cmdlets.
#
# The model is in memory (VMs, switches, disks, checkpoints, adapters). Disks are also created as empty files, so a folder scan
# finds them as it would. It is built for what the cases need, with the real cmdlets' parameter names and their error
# behaviour where a case depends on it (a name is a wildcard pattern; an unknown ID writes an error). It does not run
# anything: a VM "starts" by changing its state. It is only used for the cases a hosted runner's real Hyper-V cannot do
# (external switches, a clustered or shielded VM, an integration service that answers, replication, a job the provider
# starts); a case that real Hyper-V can run is run against the real one.
Set-StrictMode -Version Latest

function Install-HvStandIns {
    param([Parameter(Mandatory)][string]$Root)
    # An enum type is defined here only when it is not loaded yet. One can already be there for a reason that is not a fault: Windows
    # PowerShell may load the real module's assembly in the background of a fresh process (module analysis), and this function may run
    # twice. enums.txt was captured from the real types, so a loaded type is accepted when its names and values equal the file's, and
    # refused when they differ (a real type that is not what the stand-ins model). What keeps the real cmdlets out is Assert-HvBackend,
    # which checks which module Hyper-V\Get-VM resolves to, not which types are loaded.
    $enums = @{}
    foreach ($line in (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'enums.txt'))) {
        if (-not $line.Trim()) { continue }
        $f = $line.Split('|')
        $loaded = $f[0] -as [type]
        if ($null -ne $loaded) {
            $want = @($f[3].Split(',') | Sort-Object) -join ','
            $have = $null
            if ($loaded.IsEnum) { $have = @([Enum]::GetNames($loaded) | ForEach-Object { $_ + '=' + [string][long][Enum]::Parse($loaded, $_) } | Sort-Object) -join ',' }
            if ($want -ne $have) { throw "The type $($f[0]) is already loaded in this process and differs from enums.txt (names and values); the stand-ins cannot model it." }
            continue
        }
        $ns = $f[0].Substring(0, $f[0].LastIndexOf('.'))
        $name = $f[0].Substring($f[0].LastIndexOf('.') + 1)
        $members = ($f[3].Split(',') | ForEach-Object { $kv = $_.Split('='); '@' + $kv[0] + ' = ' + $kv[1] }) -join ', '
        $flags = ''
        if ($f[2] -eq 'True') { $flags = '[System.Flags] ' }
        if (-not $enums.ContainsKey($ns)) { $enums[$ns] = New-Object System.Text.StringBuilder }
        $null = $enums[$ns].AppendLine("    $flags" + "public enum $name : $($f[1].ToLowerInvariant().Replace('int32','int').Replace('uint32','uint').Replace('int64','long').Replace('uint64','ulong').Replace('int16','short').Replace('uint16','ushort')) { $members }")
    }
    if ($enums.Count -gt 0) {
        $src = ($enums.Keys | ForEach-Object { "namespace $_ {`n" + $enums[$_].ToString() + "}" }) -join "`n"
        Add-Type -TypeDefinition $src
    }

    $dropIn = Join-Path $PSScriptRoot 'standins.d'
    $module = New-Module -Name 'Hyper-V' -ArgumentList $Root, $dropIn -ScriptBlock {
        param($Root, $DropIn)
        Set-StrictMode -Version Latest
        $script:Root = $Root
        $script:Marker = 'EasyRMM.StandIn'
        $script:Cim = @{}

        function Reset-StandIn {
            $script:Vms = New-Object System.Collections.ArrayList
            $script:Switches = New-Object System.Collections.ArrayList
            $script:Snaps = New-Object System.Collections.ArrayList
            $script:Vhds = @{}
            $script:Cim = @{}
        }
        Reset-StandIn

        function New-StandInObject([string]$Type, [System.Collections.IDictionary]$Props) {
            $o = [pscustomobject]$Props
            $o.PSObject.TypeNames.Insert(0, "$script:Marker.$Type")
            return $o
        }
        function Test-StandInWildcard([string[]]$Patterns) {
            foreach ($pat in $Patterns) { if ([System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($pat)) { return $true } }
            return $false
        }
        function Get-StandInVmFrom($VM, [string]$VMName) {
            if ($null -ne $VM) { return @($VM) }
            if ($VMName) { return @(Get-VM -Name $VMName -ErrorAction Stop) }
            throw 'a virtual machine is needed'
        }
        function New-StandInFile([string]$Path) {
            $dir = Split-Path -Parent $Path
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Force -Path $dir }
            if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -ItemType File -Path $Path }
        }
        function Add-StandInDisk($Vm, [string]$Path) {
            $d = New-StandInObject 'HardDiskDrive' ([ordered]@{ Path = $Path; VMId = $Vm.Id; VMName = $Vm.Name; ControllerType = 'SCSI' })
            $Vm.HardDrives = @($Vm.HardDrives) + $d
        }

        function Get-VMHost {
            [CmdletBinding()] param()
            return (New-StandInObject 'VMHost' ([ordered]@{
                Name = 'STANDIN-HOST'; VirtualMachinePath = (Join-Path $script:Root 'vms'); VirtualHardDiskPath = (Join-Path $script:Root 'disks')
                LogicalProcessorCount = 4; MemoryCapacity = [long]16GB; EnableEnhancedSessionMode = $false }))
        }

        function Get-VM {
            [CmdletBinding(DefaultParameterSetName = 'Name')]
            param([Parameter(ParameterSetName = 'Id')][guid[]]$Id, [Parameter(ParameterSetName = 'Name', Position = 0)][string[]]$Name = @('*'))
            $found = @()
            if ($PSCmdlet.ParameterSetName -eq 'Id') {
                foreach ($g in $Id) {
                    $hit = @($script:Vms | Where-Object { $_.Id -eq $g })
                    if ($hit.Count -eq 0) { Write-Error -Message "Hyper-V was unable to find a virtual machine with ID $g." -Category ObjectNotFound -ErrorId 'InvalidParameter,Microsoft.HyperV.PowerShell.Commands.GetVM'; continue }
                    $found += $hit
                }
                return $found
            }
            foreach ($n in $Name) {
                $hit = @($script:Vms | Where-Object { $_.Name -like $n })
                if ($hit.Count -eq 0 -and -not (Test-StandInWildcard @($n))) { Write-Error -Message "Hyper-V was unable to find a virtual machine with name `"$n`"." -Category ObjectNotFound -ErrorId 'InvalidParameter,Microsoft.HyperV.PowerShell.Commands.GetVM'; continue }
                $found += $hit
            }
            return $found
        }
        function New-VM {
            [CmdletBinding()]
            param([string]$Name, [int]$Generation = 1, [long]$MemoryStartupBytes = 512MB, [switch]$NoVHD, [string]$VHDPath, [string]$SwitchName, [string]$Path)
            if (-not $Name) { $Name = 'New virtual machine' }
            if ($VHDPath -and -not $script:Vhds.ContainsKey($VHDPath.ToLowerInvariant())) {
                Write-Error -Message "The disk $VHDPath was not found." -Category ObjectNotFound; return
            }
            $id = [guid]::NewGuid()
            $base = $Path
            if (-not $base) { $base = (Get-VMHost).VirtualMachinePath }
            $vm = New-StandInObject 'VirtualMachine' ([ordered]@{
                Id = $id; Name = $Name; State = [Microsoft.HyperV.PowerShell.VMState]::Off; Generation = $Generation; Version = '12.0'
                ProcessorCount = 1; CPUUsage = 0; MemoryAssigned = 0L; MemoryDemand = 0L; MemoryStartup = $MemoryStartupBytes
                DynamicMemoryEnabled = $false; Uptime = [timespan]::Zero
                Heartbeat = $null; ReplicationHealth = [Microsoft.HyperV.PowerShell.VMReplicationHealthState]::NotApplicable
                IsClustered = $false; Notes = ''
                SecondaryOperationalStatus = @(); PrimaryOperationalStatus = [Microsoft.HyperV.PowerShell.VMOperationalStatus]::Ok
                HardDrives = @(); DVDDrives = @(); NetworkAdapters = @()
                Path = (Join-Path $base $Name); SnapshotFileLocation = (Join-Path $base $Name)
                Services = $null; Shielded = $false })
            $vm.Services = @(
                @('Guest Service Interface', $false), @('Heartbeat', $true), @('Key-Value Pair Exchange', $true), @('Shutdown', $true), @('Time Synchronization', $true), @('VSS', $true)
            ) | ForEach-Object {
                New-StandInObject 'IntegrationService' ([ordered]@{ Name = $_[0]; Id = "Microsoft:$id\$([guid]::NewGuid())"; Enabled = $_[1]; VMId = $id
                    PrimaryOperationalStatus = [Microsoft.HyperV.PowerShell.VMIntegrationComponentOperationalStatus]::Ok; SecondaryOperationalStatus = $null })
            }
            if ($VHDPath) { Add-StandInDisk $vm $VHDPath }
            $null = $script:Vms.Add($vm)
            if ($SwitchName) { Add-VMNetworkAdapter -VM $vm -SwitchName $SwitchName -Name 'Network Adapter' }
            return $vm
        }
        function Remove-VM {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline)]$VM, [string[]]$Name, [switch]$Force)
            process {
                $targets = @(Get-StandInVmFrom $VM ($Name -join ''))
                foreach ($t in $targets) {
                    if ([string]$t.State -ne 'Off') { Write-Error -Message "Deleting '$($t.Name)' failed: the virtual machine is not off." -Category InvalidOperation; continue }
                    foreach ($s in @($script:Snaps | Where-Object { $_.VMId -eq $t.Id })) { $script:Snaps.Remove($s) }
                    $script:Vms.Remove($t)
                }
            }
        }
        function Set-VM {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline)]$VM, [string]$Name, [int]$ProcessorCount, [string]$Notes, [string]$AutomaticStartAction)
            process {
                $t = @(Get-StandInVmFrom $VM $Name)[0]
                if ($PSBoundParameters.ContainsKey('ProcessorCount')) { $t.ProcessorCount = $ProcessorCount }
                if ($PSBoundParameters.ContainsKey('Notes')) { $t.Notes = $Notes }
            }
        }
        function Start-VM {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$Name)
            process {
                $t = @(Get-StandInVmFrom $VM $Name)[0]
                $t.State = [Microsoft.HyperV.PowerShell.VMState]::Running
                $t.Heartbeat = [Microsoft.HyperV.PowerShell.VMHeartbeatStatus]::NoContact
                # a dynamic MAC is given when the VM starts
                foreach ($a in @($t.NetworkAdapters)) { if ($a.MacAddress -eq '000000000000') { $a.MacAddress = '00155D' + ([guid]::NewGuid().ToString('N').Substring(0, 6).ToUpperInvariant()) } }
            }
        }
        function Stop-VM {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$Name, [switch]$TurnOff, [switch]$Force)
            process {
                $t = @(Get-StandInVmFrom $VM $Name)[0]
                $t.State = [Microsoft.HyperV.PowerShell.VMState]::Off
                $t.Heartbeat = $null
            }
        }

        function Get-VMSwitch {
            [CmdletBinding(DefaultParameterSetName = 'Name')]
            param([Parameter(ParameterSetName = 'Id')][guid[]]$Id, [Parameter(ParameterSetName = 'Name', Position = 0)][string[]]$Name = @('*'))
            if ($PSCmdlet.ParameterSetName -eq 'Id') {
                foreach ($g in $Id) {
                    $hit = @($script:Switches | Where-Object { $_.Id -eq $g })
                    if ($hit.Count -eq 0) { Write-Error -Message "Hyper-V was unable to find a virtual switch with ID $g." -Category ObjectNotFound; continue }
                    $hit
                }
                return
            }
            foreach ($n in $Name) { $script:Switches | Where-Object { $_.Name -like $n } }
        }
        function New-VMSwitch {
            [CmdletBinding()]
            param([string]$Name, [Microsoft.HyperV.PowerShell.VMSwitchType]$SwitchType = 'Private', [string]$NetAdapterName, [switch]$AllowManagementOS)
            if (@($script:Switches | Where-Object { $_.Name -ceq $Name }).Count -gt 0) { Write-Error -Message "A virtual switch named $Name already exists." -Category ResourceExists; return }
            if ($NetAdapterName) { $SwitchType = [Microsoft.HyperV.PowerShell.VMSwitchType]::External }
            $sw = New-StandInObject 'VMSwitch' ([ordered]@{ Id = [guid]::NewGuid(); Name = $Name; SwitchType = $SwitchType; NetAdapterInterfaceDescription = $NetAdapterName; AllowManagementOS = [bool]$AllowManagementOS })
            $null = $script:Switches.Add($sw)
            return $sw
        }
        function Remove-VMSwitch {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline)]$VMSwitch, [string[]]$Name, [switch]$Force)
            process {
                $targets = @()
                if ($null -ne $VMSwitch) { $targets = @($VMSwitch) } else { $targets = @(Get-VMSwitch -Name $Name) }
                foreach ($t in $targets) { $script:Switches.Remove($t) }
            }
        }

        function New-VHD {
            [CmdletBinding()]
            param([Parameter(Mandatory)][string]$Path, [long]$SizeBytes, [switch]$Dynamic, [switch]$Fixed, [switch]$Differencing, [string]$ParentPath)
            $key = $Path.ToLowerInvariant()
            if ($script:Vhds.ContainsKey($key) -or (Test-Path -LiteralPath $Path)) { Write-Error -Message "The file $Path already exists." -Category ResourceExists; return }
            if ($Differencing) {
                if (-not $script:Vhds.ContainsKey($ParentPath.ToLowerInvariant())) { Write-Error -Message "The parent $ParentPath was not found." -Category ObjectNotFound; return }
                $type = [Microsoft.Vhd.PowerShell.VhdType]::Differencing
            } elseif ($Fixed) { $type = [Microsoft.Vhd.PowerShell.VhdType]::Fixed } else { $type = [Microsoft.Vhd.PowerShell.VhdType]::Dynamic }
            New-StandInFile $Path
            $fmt = [Microsoft.Vhd.PowerShell.VhdFormat]::VHDX
            if ([System.IO.Path]::GetExtension($Path) -ieq '.vhd') { $fmt = [Microsoft.Vhd.PowerShell.VhdFormat]::VHD }
            $v = New-StandInObject 'VirtualHardDisk' ([ordered]@{ Path = $Path; ParentPath = $ParentPath; VhdType = $type; VhdFormat = $fmt; Size = $SizeBytes; FileSize = 4MB })
            $script:Vhds[$key] = $v
            return $v
        }
        function Get-VHD {
            [CmdletBinding()] param([Parameter(Mandatory)][string]$Path)
            $key = $Path.ToLowerInvariant()
            if (-not $script:Vhds.ContainsKey($key)) { Write-Error -Message "The system cannot find the file specified: $Path" -Category ObjectNotFound -ErrorId 'FileNotFound,Microsoft.Vhd.PowerShell.Commands.GetVhd'; return }
            return $script:Vhds[$key]
        }
        function Add-VMHardDiskDrive {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$VMName, [Parameter(Mandatory)][string]$Path)
            process {
                if (-not $script:Vhds.ContainsKey($Path.ToLowerInvariant())) { Write-Error -Message "The disk $Path was not found." -Category ObjectNotFound; return }
                $t = @(Get-StandInVmFrom $VM $VMName)[0]
                Add-StandInDisk $t $Path
            }
        }
        function Add-VMDvdDrive {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$VMName, [string]$Path)
            process {
                $t = @(Get-StandInVmFrom $VM $VMName)[0]
                if ($Path -and -not (Test-Path -LiteralPath $Path)) { Write-Error -Message "The file $Path was not found." -Category ObjectNotFound; return }
                # A new drive sits on controller 0 at the next free location, as Hyper-V places one; the scripts read ControllerNumber/ControllerLocation to target it (e.g. eject).
                $d = New-StandInObject 'DvdDrive' ([ordered]@{ Path = $Path; VMId = $t.Id; VMName = $t.Name; ControllerNumber = 0; ControllerLocation = @($t.DVDDrives).Count })
                $t.DVDDrives = @($t.DVDDrives) + $d
            }
        }

        function Checkpoint-VM {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$Name, [string]$SnapshotName)
            process {
                $t = @(Get-StandInVmFrom $VM $Name)[0]
                $mine = @($script:Snaps | Where-Object { $_.VMId -eq $t.Id } | Sort-Object CreationTime)
                $parent = ''
                if ($mine.Count -gt 0) { $parent = $mine[$mine.Count - 1].Name }
                if (-not $SnapshotName) { $SnapshotName = "$($t.Name) - ($([datetime]::Now))" }
                $frozen = @($t.HardDrives | ForEach-Object { New-StandInObject 'HardDiskDrive' ([ordered]@{ Path = $_.Path; VMId = $t.Id; VMName = $t.Name; ControllerType = $_.ControllerType }) })
                $dvds = @($t.DVDDrives | ForEach-Object { New-StandInObject 'DvdDrive' ([ordered]@{ Path = $_.Path; VMId = $t.Id; VMName = $t.Name; ControllerNumber = $_.ControllerNumber; ControllerLocation = $_.ControllerLocation }) })
                # Each disk is now read through a new differencing disk next to it, as Hyper-V does.
                $live = @()
                foreach ($d in $t.HardDrives) {
                    $dir = Split-Path -Parent $d.Path
                    $child = Join-Path $dir ((Split-Path -Leaf $d.Path).Split('.')[0] + '_' + [guid]::NewGuid().ToString().ToUpperInvariant() + '.avhdx')
                    $null = New-VHD -Path $child -Differencing -ParentPath $d.Path
                    $live += (New-StandInObject 'HardDiskDrive' ([ordered]@{ Path = $child; VMId = $t.Id; VMName = $t.Name; ControllerType = $d.ControllerType }))
                }
                $t.HardDrives = $live
                $snap = New-StandInObject 'Snapshot' ([ordered]@{
                    Id = [guid]::NewGuid(); Name = $SnapshotName; VMId = $t.Id; VMName = $t.Name; ParentSnapshotName = $parent
                    HardDrives = $frozen; DVDDrives = $dvds; CreationTime = [datetime]::UtcNow.AddMilliseconds($script:Snaps.Count) })
                $null = $script:Snaps.Add($snap)
            }
        }
        function Get-VMSnapshot {
            [CmdletBinding()]
            param([guid]$Id, [Parameter(ValueFromPipeline)]$VM, [string]$VMName, [string]$Name)
            process {
                if ($PSBoundParameters.ContainsKey('Id')) {
                    $hit = @($script:Snaps | Where-Object { $_.Id -eq $Id })
                    if ($hit.Count -eq 0) { Write-Error -Message "Hyper-V was unable to find a checkpoint with ID $Id." -Category ObjectNotFound; return }
                    return $hit
                }
                $vmIds = @()
                if ($null -ne $VM) { $vmIds = @($VM | ForEach-Object { $_.Id }) }
                elseif ($VMName) { $vmIds = @(Get-VM -Name $VMName -ErrorAction Stop | ForEach-Object { $_.Id }) }
                $rows = @($script:Snaps | Where-Object { $vmIds -contains $_.VMId })
                if ($PSBoundParameters.ContainsKey('Name')) { $rows = @($rows | Where-Object { $_.Name -like $Name }) }
                return $rows
            }
        }
        function Remove-VMSnapshot {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VMSnapshot)
            process { $script:Snaps.Remove($VMSnapshot) }
        }

        function Add-VMNetworkAdapter {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$VMName, [string]$SwitchName, [string]$Name = 'Network Adapter')
            process {
                $t = @(Get-StandInVmFrom $VM $VMName)[0]
                $a = New-StandInObject 'NetworkAdapter' ([ordered]@{ Name = $Name; Id = "Microsoft:$($t.Id)\$([guid]::NewGuid().ToString().ToUpperInvariant())"
                    VMId = $t.Id; VMName = $t.Name; IsManagementOs = $false; MacAddress = '000000000000'; DynamicMacAddressEnabled = $true; SwitchName = $SwitchName })
                $t.NetworkAdapters = @($t.NetworkAdapters) + $a
            }
        }
        function Get-VMNetworkAdapter {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [switch]$All, [switch]$ManagementOS)
            process {
                if ($All) { foreach ($v in $script:Vms) { $v.NetworkAdapters }; return }
                foreach ($v in @($VM)) { $v.NetworkAdapters }
            }
        }
        function Get-VMIntegrationService {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [string]$VMName)
            process { foreach ($v in @(Get-StandInVmFrom $VM $VMName)) { $v.Services } }
        }
        function Get-VMSecurity {
            [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM)
            process { return (New-StandInObject 'VMSecurity' ([ordered]@{ Shielded = [bool]$VM.Shielded; TpmEnabled = $false })) }
        }

        # --- WMI: root\virtualization\v2, from the model
        function Set-StandInCimResult([string]$Method, [int]$ReturnValue, [string]$JobId = '') {
            $script:Cim[$Method] = [pscustomobject]@{ ReturnValue = [uint32]$ReturnValue; Job = $(if ($JobId) { [pscustomobject]@{ InstanceID = $JobId } } else { $null }) }
        }
        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName, [string]$Namespace, [string]$Filter, [string[]]$Property)
            if ($Namespace -ne 'root\virtualization\v2') {
                return (CimCmdlets\Get-CimInstance @PSBoundParameters)
            }
            switch ($ClassName) {
                'Msvm_VirtualSystemSettingData' {
                    $rows = @()
                    foreach ($v in $script:Vms) {
                        $rows += [pscustomobject]@{ VirtualSystemIdentifier = $v.Id.ToString().ToUpperInvariant(); VirtualSystemType = 'Microsoft:Hyper-V:System:Realized'
                            BIOSSerialNumber = ('0000-' + $v.Id.ToString().Substring(0, 8)); BIOSGUID = ('{' + $v.Id.ToString().ToUpperInvariant() + '}') }
                    }
                    foreach ($s in $script:Snaps) {
                        $rows += [pscustomobject]@{ VirtualSystemIdentifier = $s.VMId.ToString().ToUpperInvariant(); VirtualSystemType = 'Microsoft:Hyper-V:Snapshot:Realized'
                            BIOSSerialNumber = 'snapshot-row'; BIOSGUID = '' }
                    }
                    if ($Filter -match "VirtualSystemType='([^']+)'") { $want = $Matches[1]; $rows = @($rows | Where-Object { $_.VirtualSystemType -eq $want }) }
                    return $rows
                }
                'Msvm_VirtualSystemManagementService' {
                    return [pscustomobject]@{ ElementName = 'Hyper-V Virtual System Management Service'; PSTypeName = 'EasyRMM.StandIn.CimService' }
                }
                default { return @() }
            }
        }
        function Invoke-CimMethod {
            [CmdletBinding()]
            param($InputObject, [string]$MethodName, $Arguments)
            if ($null -ne $InputObject -and @($InputObject.PSObject.TypeNames) -contains 'EasyRMM.StandIn.CimService') {
                if ($script:Cim.ContainsKey($MethodName)) { return $script:Cim[$MethodName] }
                return [pscustomobject]@{ ReturnValue = [uint32]0; Job = $null }
            }
            return (CimCmdlets\Invoke-CimMethod @PSBoundParameters)
        }

        # A work package's own stand-ins are a file of theirs in standins.d (<area>.ps1). Each is dot-sourced here, in the module's scope, so it
        # can add functions and use $script:Vms, $script:Switches, $script:Snaps and the helpers above. An empty folder adds nothing.
        if ($DropIn -and (Test-Path -LiteralPath $DropIn -PathType Container)) {
            foreach ($dropFile in @(Get-ChildItem -LiteralPath $DropIn -Filter '*.ps1' -File | Sort-Object Name)) { . $dropFile.FullName }
        }
    }
    $module | Import-Module -Global -Force
    Reset-StandIn
    return $module
}
