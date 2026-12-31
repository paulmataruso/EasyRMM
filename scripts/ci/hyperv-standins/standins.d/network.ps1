# Stand-ins of WP-X (external virtual switches): what the external switch scripts and their way back (Restore-ChangeState) need beyond the
# base stand-ins. Dot-sourced inside the stand-in module (see standins.ps1), after the base functions, which these replace where they
# share a name: New-VMSwitch (adds -NetAdapterInterfaceDescription and a Boolean -AllowManagementOS, as the real cmdlet takes them),
# Get-VMNetworkAdapter (adds -ManagementOS, from $script:MgmtAdapters), Get-VMNetworkAdapterVlan, Set-VMSwitch and Rename-VMSwitch.
# Nothing here reaches the real network: the host-side cmdlets (Get-NetAdapter and the rest) are stubbed by the cases themselves.
$script:MgmtAdapters = New-Object System.Collections.ArrayList
$script:VlanModes = @{}

function New-VMSwitch {
    [CmdletBinding()]
    param([string]$Name, [Microsoft.HyperV.PowerShell.VMSwitchType]$SwitchType = 'Private', [string]$NetAdapterName, [string]$NetAdapterInterfaceDescription, $AllowManagementOS = $false)
    if (@($script:Switches | Where-Object { $_.Name -ceq $Name }).Count -gt 0) { Write-Error -Message "A virtual switch named $Name already exists." -Category ResourceExists; return }
    $desc = $NetAdapterInterfaceDescription
    if ($NetAdapterName) { $desc = $NetAdapterName }
    if ($desc) { $SwitchType = [Microsoft.HyperV.PowerShell.VMSwitchType]::External }
    $sw = New-StandInObject 'VMSwitch' ([ordered]@{ Id = [guid]::NewGuid(); Name = $Name; SwitchType = $SwitchType; NetAdapterInterfaceDescription = $desc
        AllowManagementOS = [bool]$AllowManagementOS; Notes = ''; EmbeddedTeamingEnabled = $false; NetAdapterInterfaceDescriptions = @($(if ($desc) { $desc } else { @() })) })
    $null = $script:Switches.Add($sw)
    return $sw
}

# The real cmdlet changes a switch in place: a type, the adapter it is bound to, the sharing with the host and the notes.
function Set-VMSwitch {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$VMSwitch, [Microsoft.HyperV.PowerShell.VMSwitchType]$SwitchType, [string]$NetAdapterInterfaceDescription, [string]$NetAdapterName, $AllowManagementOS, [string]$Notes)
    process {
        $t = @($script:Switches | Where-Object { $_.Id -eq $VMSwitch.Id })[0]
        $desc = $NetAdapterInterfaceDescription
        if ($NetAdapterName) { $desc = $NetAdapterName }
        if ($PSBoundParameters.ContainsKey('SwitchType')) {
            $t.SwitchType = $SwitchType
            if ($SwitchType -ne [Microsoft.HyperV.PowerShell.VMSwitchType]::External) { $t.NetAdapterInterfaceDescription = ''; $t.NetAdapterInterfaceDescriptions = @() }
        }
        if ($desc) {
            $t.SwitchType = [Microsoft.HyperV.PowerShell.VMSwitchType]::External
            $t.NetAdapterInterfaceDescription = $desc
            $t.NetAdapterInterfaceDescriptions = @($desc)
        }
        if ($PSBoundParameters.ContainsKey('AllowManagementOS')) { $t.AllowManagementOS = [bool]$AllowManagementOS }
        if ($PSBoundParameters.ContainsKey('Notes')) { $t.Notes = $Notes }
    }
}
function Rename-VMSwitch {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$VMSwitch, [string]$NewName)
    process {
        $t = @($script:Switches | Where-Object { $_.Id -eq $VMSwitch.Id })[0]
        $t.Name = $NewName
    }
}

# The host's own adapters on a switch: a case adds one with Add-StandInMgmtAdapter.
function Add-StandInMgmtAdapter($Switch, [string]$Name, [string]$Mode = 'Untagged', [string]$DeviceId = '') {
    $a = New-StandInObject 'NetworkAdapter' ([ordered]@{ Name = $Name; DeviceId = $DeviceId; Id = "Microsoft:host\$([guid]::NewGuid().ToString().ToUpperInvariant())"; IsManagementOs = $true
        SwitchId = $Switch.Id; SwitchName = $Switch.Name; MacAddress = '000000000000'; DynamicMacAddressEnabled = $true })
    $script:VlanModes[[string]$a.Id] = $Mode
    $null = $script:MgmtAdapters.Add($a)
    return $a
}
function Clear-StandInMgmtAdapters { $script:MgmtAdapters.Clear(); $script:VlanModes.Clear() }

function Get-VMNetworkAdapter {
    [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VM, [switch]$All, [switch]$ManagementOS)
    process {
        if ($ManagementOS) { foreach ($m in $script:MgmtAdapters) { $m }; return }
        if ($All) { foreach ($v in $script:Vms) { $v.NetworkAdapters }; return }
        foreach ($v in @($VM)) { $v.NetworkAdapters }
    }
}
# Only what a case changes on a stand-in: "protected network", the setting a clustered virtual machine's adapter takes.
function Set-VMNetworkAdapter {
    [CmdletBinding()] param($VMNetworkAdapter, [bool]$NotMonitoredInCluster)
    Add-Member -InputObject $VMNetworkAdapter -NotePropertyName ClusterMonitored -NotePropertyValue (-not $NotMonitoredInCluster) -Force
}
# Connecting and disconnecting one adapter: what the change of a clustered virtual machine's switch needs, and its way back.
function Connect-VMNetworkAdapter {
    [CmdletBinding()] param($VMNetworkAdapter, $VMSwitch)
    Add-Member -InputObject $VMNetworkAdapter -NotePropertyName SwitchName -NotePropertyValue ([string]$VMSwitch.Name) -Force
    Add-Member -InputObject $VMNetworkAdapter -NotePropertyName SwitchId -NotePropertyValue $VMSwitch.Id -Force
}
function Disconnect-VMNetworkAdapter {
    [CmdletBinding()] param($VMNetworkAdapter)
    Add-Member -InputObject $VMNetworkAdapter -NotePropertyName SwitchName -NotePropertyValue '' -Force
    Add-Member -InputObject $VMNetworkAdapter -NotePropertyName SwitchId -NotePropertyValue $null -Force
}
function Get-VMNetworkAdapterVlan {
    [CmdletBinding()] param([Parameter(ValueFromPipeline)]$VMNetworkAdapter)
    process {
        $mode = 'Untagged'
        if ($script:VlanModes.ContainsKey([string]$VMNetworkAdapter.Id)) { $mode = $script:VlanModes[[string]$VMNetworkAdapter.Id] }
        return (New-StandInObject 'VMNetworkAdapterVlan' ([ordered]@{ OperationMode = $mode; AccessVlanId = 0 }))
    }
}
