<#
.SYNOPSIS
Shows the Wi-Fi adapter, its connection (network, signal, radio type, channel, security, rates) and the saved networks.

.DESCRIPTION
EasyRMM built-in script win.network.wifi-status. Read-only. It lists the saved networks by name and never asks
Windows for their passwords.
Exit code 0 always, unless Windows cannot be asked at all; a computer without a Wi-Fi adapter is not a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-14} {1}' -f ($Name + ':'), $Value)
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Format-Speed {
    param($BitsPerSecond)
    $bits = [double]$BitsPerSecond
    $invariant = [cultureinfo]::InvariantCulture
    if ($bits -ge 1e9) { return ([math]::Round($bits / 1e9, 1)).ToString($invariant) + ' Gbps' }
    if ($bits -ge 1e6) { return ([math]::Round($bits / 1e6, 1)).ToString($invariant) + ' Mbps' }
    if ($bits -gt 0) { return ([math]::Round($bits / 1e3, 1)).ToString($invariant) + ' Kbps' }
    'unknown'
}

# netsh prints "label : value" lines in the computer's language. The value is what follows the first " : ".
function Get-NetshValue {
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -match '^\s+\S.*?\s:\s(.+)$') { $Matches[1].Trim() }
    }
}

# 9 is the number NDIS gives native 802.11, which is Wi-Fi.
$adapters = @(Get-NetAdapter | Where-Object { $_.NdisPhysicalMedium -eq 9 } | Sort-Object -Property Name)
if ($adapters.Count -eq 0) {
    Write-Output 'Result: this computer has no Wi-Fi adapter (one that is disabled in Windows does not count).'
    exit 0
}

$profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue)
$summary = @()
foreach ($adapter in $adapters) {
    $isUp = $adapter.Status -eq 'Up'
    $network = $profiles | Where-Object { $_.InterfaceIndex -eq $adapter.InterfaceIndex } | Select-Object -First 1
    Write-Output ('== Wi-Fi adapter {0} ==' -f $adapter.Name)
    Write-Pair 'Description' $adapter.InterfaceDescription
    Write-Pair 'MAC address' $(if ($adapter.MacAddress) { $adapter.MacAddress } else { 'none' })
    Write-Pair 'Driver' ('{0} of {1}' -f $adapter.DriverVersion, $adapter.DriverDate)
    Write-Pair 'State' $(if ($isUp) { 'connected' } else { 'not connected ({0})' -f "$($adapter.Status)".ToLower() })
    if ($isUp) {
        Write-Pair 'Link speed' ('receives at {0}, sends at {1}' -f (Format-Speed $adapter.ReceiveLinkSpeed), (Format-Speed $adapter.TransmitLinkSpeed))
        if ($network) { Write-Pair 'Network' ('{0} ({1} profile)' -f $network.Name, "$($network.NetworkCategory)".ToLower()) }
        $where = if ($network) { ' to the network "{0}"' -f $network.Name } else { '' }
        $summary += '{0} is connected{1} at {2}' -f $adapter.Name, $where, (Format-Speed $adapter.ReceiveLinkSpeed)
    } else {
        $summary += '{0} is not connected' -f $adapter.Name
    }
    Write-Output ''
}

# The details of the connection and the saved networks are the WLAN service's to give.
$service = Get-Service -Name WlanSvc -ErrorAction SilentlyContinue
if (-not $service -or $service.Status -ne 'Running') {
    Write-Output 'The WLAN AutoConfig service (WlanSvc) is not running, so Windows has no connection details and no saved networks to show.'
    Write-Output ''
    Write-Output ('Result: {0}; the WLAN service is not running.' -f ($summary -join '; '))
    exit 0
}
$netsh = Join-Path -Path $env:SystemRoot -ChildPath 'System32\netsh.exe'

Write-Output '== Connection, as Windows reports it =='
$lines = @(Invoke-Native $netsh @('wlan', 'show', 'interfaces') | Where-Object { $_.Trim() })
$lines | ForEach-Object { Write-Output $_.TrimEnd() }
Write-Output ''
# netsh ends well even when it has nothing to tell, so what counts is that it printed values.
$values = @(Get-NetshValue $lines)
$detailsShown = $script:NativeExit -eq 0 -and $values.Count -gt 0
# The signal is the one value that is a percentage.
$signal = @($values | Where-Object { $_ -match '^\d{1,3}\s?%$' } | Select-Object -First 1)

Write-Output '== Saved networks, as Windows reports them =='
$lines = @(Invoke-Native $netsh @('wlan', 'show', 'profiles') | Where-Object { $_.Trim() })
$lines | ForEach-Object { Write-Output $_.TrimEnd() }
$saved = @()
if ($script:NativeExit -eq 0) { $saved = @(Get-NetshValue $lines | Sort-Object -Unique) }
if ($saved.Count -gt 0) { Write-Output 'Their passwords are not read.' }
Write-Output ''

$result = $summary -join '; '
if ($signal.Count -gt 0 -and $adapters.Count -eq 1) { $result += ', signal {0}' -f ($signal[0] -replace '\s', '') }
if ($saved.Count -eq 1) { $result += '; 1 saved network' } elseif ($saved.Count -gt 1) { $result += '; {0} saved networks' -f $saved.Count }
if (-not $detailsShown) { $result += '; Windows did not give the details of the connection (see above)' }
Write-Output ('Result: {0}.' -f $result)
exit 0
