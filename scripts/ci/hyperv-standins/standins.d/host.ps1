# Stand-ins of WP-H (host settings and health): Get-VMHost with the settings host_set changes, and Set-VMHost. Dot-sourced inside the
# stand-in module (see standins.ps1), after the base Get-VMHost, which this replaces.
$script:HostOverride = @{}
# A case sets this (inside the module) to make a change of NUMA spanning fail the way Hyper-V's does while a virtual machine runs.
$script:HostFailNuma = $false

function Get-VMHost {
    [CmdletBinding()] param()
    $d = [ordered]@{
        Name = 'STANDIN-HOST'; VirtualMachinePath = (Join-Path $script:Root 'vms'); VirtualHardDiskPath = (Join-Path $script:Root 'disks')
        VirtualMachineMigrationPerformanceOption = 'Compression'
        LogicalProcessorCount = 4; MemoryCapacity = [long]16GB; EnableEnhancedSessionMode = $false; NumaSpanningEnabled = $true
    }
    foreach ($k in @($script:HostOverride.Keys)) { $d[$k] = $script:HostOverride[$k] }
    return (New-StandInObject 'VMHost' $d)
}

function Set-VMHost {
    [CmdletBinding()]
    param([string]$VirtualMachinePath, [string]$VirtualHardDiskPath, [bool]$NumaSpanningEnabled, [bool]$EnableEnhancedSessionMode)
    if ($PSBoundParameters.ContainsKey('NumaSpanningEnabled') -and $script:HostFailNuma) { throw 'The operation cannot be performed while the virtual machine is in its current state.' }
    foreach ($k in @('VirtualMachinePath', 'VirtualHardDiskPath', 'NumaSpanningEnabled', 'EnableEnhancedSessionMode')) {
        if ($PSBoundParameters.ContainsKey($k)) { $script:HostOverride[$k] = $PSBoundParameters[$k] }
    }
}
