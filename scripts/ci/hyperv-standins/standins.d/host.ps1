# Stand-ins of WP-H (host settings and health): Get-VMHost with the settings host_set changes, and Set-VMHost. Dot-sourced inside the
# stand-in module (see standins.ps1), after the base Get-VMHost, which this replaces.
$script:HostOverride = @{}

function Get-VMHost {
    [CmdletBinding()] param()
    $d = [ordered]@{
        Name = 'STANDIN-HOST'; VirtualMachinePath = (Join-Path $script:Root 'vms'); VirtualHardDiskPath = (Join-Path $script:Root 'disks')
        LogicalProcessorCount = 4; MemoryCapacity = [long]16GB; EnableEnhancedSessionMode = $false; NumaSpanningEnabled = $true
    }
    foreach ($k in @($script:HostOverride.Keys)) { $d[$k] = $script:HostOverride[$k] }
    return (New-StandInObject 'VMHost' $d)
}

function Set-VMHost {
    [CmdletBinding()]
    param([string]$VirtualMachinePath, [string]$VirtualHardDiskPath, [bool]$NumaSpanningEnabled, [bool]$EnableEnhancedSessionMode)
    foreach ($k in @('VirtualMachinePath', 'VirtualHardDiskPath', 'NumaSpanningEnabled', 'EnableEnhancedSessionMode')) {
        if ($PSBoundParameters.ContainsKey($k)) { $script:HostOverride[$k] = $PSBoundParameters[$k] }
    }
}
