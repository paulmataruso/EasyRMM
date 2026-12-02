<#
.SYNOPSIS
Lists the roles, role services and features installed on a Windows Server; on other Windows, the optional features that are turned on.

.DESCRIPTION
EasyRMM built-in script win.server.roles-and-features. Read-only.
Exit code 0: the list was made. Exit code 1: Windows did not give the list.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim() -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem
# ProductType 1 is a workstation; 2 is a domain controller and 3 another server.
$isServer = ($os.ProductType -ne 1)
$version = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
$installation = ''
if ($null -ne $version -and $version.InstallationType) { $installation = ' ({0} installation)' -f $version.InstallationType }
Write-Output ('{0}{1}' -f "$($os.Caption)".Trim(), $installation)
Write-Output ''

if (-not $isServer) {
    # Not a server: the optional Windows features that are turned on (state 1) are the nearest thing.
    Write-Output '== Optional Windows features that are turned on =='
    $features = @(Get-CimInstance -ClassName Win32_OptionalFeature -Filter 'InstallState = 1' | Sort-Object -Property Name)
    if ($features.Count -eq 0) {
        Write-Output 'None.'
    } else {
        Write-Table @($features | ForEach-Object { [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.Caption } })
    }
    Write-Output ''
    Write-Output ('Result: this is not Windows Server, so it has no server roles; {0} optional Windows features are turned on.' -f $features.Count)
    exit 0
}

if (-not (Get-Command -Name Get-WindowsFeature -ErrorAction SilentlyContinue)) {
    # Without Server Manager's cmdlets, Windows still lists what is installed, though not of which kind.
    $plain = @(Get-CimInstance -ClassName Win32_ServerFeature -ErrorAction SilentlyContinue | Sort-Object -Property Name)
    if ($plain.Count -eq 0) {
        Write-Output 'Result: this server does not have the Server Manager cmdlets, and Windows gave no list of installed roles and features.'
        exit 1
    }
    Write-Output '== Installed roles, role services and features =='
    $plain | ForEach-Object { Write-Output ('  ' + $_.Name) }
    Write-Output ''
    Write-Output ('Result: {0} roles, role services and features are installed (this server does not say which is which).' -f $plain.Count)
    exit 0
}

try {
    $all = @(Get-WindowsFeature)
} catch {
    Write-Output ('Result: Windows did not give the list of roles and features: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}
$installed = @($all | Where-Object { $_.Installed })
$names = @{}
foreach ($feature in $all) { $names["$($feature.Name)"] = "$($feature.DisplayName)" }

function Get-Rows {
    # The installed items of one kind, with the item each belongs to.
    param([string]$Kind)
    @($installed | Where-Object { "$($_.FeatureType)" -eq $Kind } | ForEach-Object {
        $parent = "$($_.Parent)"
        if ($parent -ne '' -and $names.ContainsKey($parent)) { $parent = $names[$parent] }
        [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.DisplayName; 'Part of' = $parent }
    })
}

$roles = @(Get-Rows 'Role')
$services = @(Get-Rows 'Role Service')
$features = @(Get-Rows 'Feature')

Write-Output '== Roles =='
if ($roles.Count -eq 0) { Write-Output 'None.' } else { Write-Table @($roles | Select-Object -Property Name, 'Display name') }
Write-Output ''
Write-Output '== Role services =='
if ($services.Count -eq 0) { Write-Output 'None.' } else { Write-Table $services }
Write-Output ''
Write-Output '== Features =='
if ($features.Count -eq 0) { Write-Output 'None.' } else { Write-Table $features }
Write-Output ''

# An installation or removal that waits for a restart.
$pending = @($all | Where-Object { "$($_.InstallState)" -eq 'InstallPending' -or "$($_.InstallState)" -eq 'UninstallPending' })
if ($pending.Count -gt 0) {
    Write-Output '== Waiting for a restart =='
    Write-Table @($pending | ForEach-Object { [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.DisplayName; State = "$($_.InstallState)" } })
    Write-Output ''
}

$result = 'Result: {0} roles, {1} role services and {2} features are installed' -f $roles.Count, $services.Count, $features.Count
if ($roles.Count -gt 0) { $result += '; the roles: ' + (($roles | ForEach-Object { $_.'Display name' }) -join ', ') }
$result += '.'
if ($pending.Count -gt 0) { $result += ' {0} changes wait for a restart.' -f $pending.Count }
Write-Output $result
exit 0
