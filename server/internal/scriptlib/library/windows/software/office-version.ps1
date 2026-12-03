<#
.SYNOPSIS
Shows which Microsoft 365 Apps or Office is installed: products, version, 32- or 64-bit, update channel, updates on or off.

.DESCRIPTION
EasyRMM built-in script win.software.office-version. Read-only.
It reads the Click-to-Run configuration and the list of installed programs; it starts nothing.
Exit code 0 always: a computer without Office is said to have none.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-16} {1}' -f ($Name + ':'), $Value)
}

function Get-Text {
    param($Key, [string]$ValueName)
    $value = $Key.GetValue($ValueName, $null)
    if ($null -eq $value) { return '' }
    (("$value") -replace '[\x00-\x1f]', ' ').Trim()
}

function Open-Key {
    # A key of the machine's registry on its 64-bit or 32-bit side; $null when it is not there.
    param([string]$View, [string]$Path)
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]$View)
    try {
        try { return $root.OpenSubKey($Path) } catch { return $null }
    } finally {
        $root.Close()
    }
}

function Get-ChannelName {
    param([string]$Channel)
    # Click-to-Run names a channel by the address it updates from, which ends in the channel's ID.
    $names = @{
        '492350f6-3a01-4f97-b9c0-c7c6ddf67d60' = 'Current Channel'
        '64256afe-f5d9-4f86-8936-8840a6a4f5be' = 'Current Channel (Preview)'
        '5440fd1f-7ecb-4221-8110-145efaa6372f' = 'Beta Channel'
        '55336b82-a18d-4dd6-b5f6-9e5095c314a6' = 'Monthly Enterprise Channel'
        '7ffbc6bf-bc32-4f92-8982-f9dd17fd3114' = 'Semi-Annual Enterprise Channel'
        'b8f9b850-328d-4355-9145-c59439a0c4cf' = 'Semi-Annual Enterprise Channel (Preview)'
        'f2e724c1-748f-4b47-8fb8-8e0d210e9208' = 'Office LTSC 2019 (perpetual, volume licensed)'
        '5030841d-c919-4594-8d2d-84ae4f96e58e' = 'Office LTSC 2021 (perpetual, volume licensed)'
        '7983bac0-e531-40cf-be00-fd24fe66619c' = 'Office LTSC 2024 (perpetual, volume licensed)'
    }
    if ($Channel -eq '') { return 'not recorded' }
    if ($Channel -match '([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})') {
        $id = $Matches[1].ToLowerInvariant()
        if ($names.ContainsKey($id)) { return $names[$id] }
        return 'a channel this script does not know ({0})' -f $id
    }
    # A policy names the channel by a word.
    $words = @{
        'Current'                 = 'Current Channel'
        'CurrentPreview'          = 'Current Channel (Preview)'
        'FirstReleaseCurrent'     = 'Current Channel (Preview)'
        'BetaChannel'             = 'Beta Channel'
        'InsiderFast'             = 'Beta Channel'
        'MonthlyEnterprise'       = 'Monthly Enterprise Channel'
        'SemiAnnual'              = 'Semi-Annual Enterprise Channel'
        'Deferred'                = 'Semi-Annual Enterprise Channel'
        'SemiAnnualPreview'       = 'Semi-Annual Enterprise Channel (Preview)'
        'FirstReleaseDeferred'    = 'Semi-Annual Enterprise Channel (Preview)'
        'PerpetualVL2019'         = 'Office LTSC 2019 (perpetual, volume licensed)'
        'PerpetualVL2021'         = 'Office LTSC 2021 (perpetual, volume licensed)'
        'PerpetualVL2024'         = 'Office LTSC 2024 (perpetual, volume licensed)'
    }
    if ($words.ContainsKey($Channel)) { return $words[$Channel] }
    $Channel
}

$is64 = [Environment]::Is64BitOperatingSystem
$views = if ($is64) { @(@{ View = 'Registry64'; Bits = '64-bit' }, @{ View = 'Registry32'; Bits = '32-bit' }) } else { @(@{ View = 'Default'; Bits = '32-bit' }) }

# What the installed programs' list says: the Click-to-Run products by name and language, and Office set up by Windows Installer.
$clickToRunProducts = @()
$msiOffice = @()
foreach ($view in $views) {
    $uninstall = Open-Key $view.View 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    if ($null -eq $uninstall) { continue }
    try {
        foreach ($id in $uninstall.GetSubKeyNames()) {
            $key = $null
            try { $key = $uninstall.OpenSubKey($id) } catch { $key = $null }
            if ($null -eq $key) { continue }
            try {
                $display = Get-Text $key 'DisplayName'
                $command = Get-Text $key 'UninstallString'
                if ($display -eq '' -or (Get-Text $key 'SystemComponent') -eq '1') { continue }
                if ($command -match '(?i)OfficeClickToRun\.exe') {
                    $clickToRunProducts += [pscustomobject]@{ Name = $display; Version = Get-Text $key 'DisplayVersion' }
                } elseif ($command -match '(?i)Office Setup Controller\\setup\.exe') {
                    # The suites and programs that Office's own setup installed from Windows Installer packages (2007 to 2016).
                    $msiOffice += [pscustomobject]@{ Name = $display; Version = Get-Text $key 'DisplayVersion'; Bits = $view.Bits }
                }
            } finally {
                $key.Close()
            }
        }
    } finally {
        $uninstall.Close()
    }
}

$summary = @()

# Click-to-Run keeps its configuration on the registry's own side, whatever the bits of Office.
$configuration = Open-Key $views[0].View 'SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
$releaseIds = if ($null -ne $configuration) { Get-Text $configuration 'ProductReleaseIds' } else { '' }
if ($null -ne $configuration -and $releaseIds -ne '') {
    $version = Get-Text $configuration 'VersionToReport'
    if ($version -eq '') { $version = Get-Text $configuration 'ClientVersionToReport' }
    $platform = Get-Text $configuration 'Platform'
    $bits = switch ($platform) { 'x64' { '64-bit' } 'x86' { '32-bit' } 'arm64' { 'ARM64' } default { 'not recorded' } }
    $channelAddress = Get-Text $configuration 'UpdateChannel'
    if ($channelAddress -eq '') { $channelAddress = Get-Text $configuration 'CDNBaseUrl' }
    $channel = Get-ChannelName $channelAddress
    $updates = if ((Get-Text $configuration 'UpdatesEnabled') -eq 'False') { 'off (turned off in the Office configuration)' } else { 'on' }

    # A policy overrules what the configuration says.
    $policyChannel = ''
    $policy = Open-Key $views[0].View 'SOFTWARE\Policies\Microsoft\office\16.0\common\officeupdate'
    if ($null -ne $policy) {
        $automatic = Get-Text $policy 'enableautomaticupdates'
        if ($automatic -eq '0') { $updates = 'off (turned off by policy)' }
        if ($automatic -eq '1') { $updates = 'on (set by policy)' }
        $policyChannel = Get-Text $policy 'updatebranch'
        $policy.Close()
    }

    Write-Output '== Microsoft 365 Apps and Office (Click-to-Run) =='
    Write-Pair 'Version' $(if ($version -ne '') { $version } else { 'not recorded' })
    Write-Pair 'Bits' $bits
    Write-Pair 'Update channel' $channel
    if ($policyChannel -ne '') { Write-Pair 'Channel policy' ('{0} (a policy sets it; it applies from the next update)' -f (Get-ChannelName $policyChannel)) }
    Write-Pair 'Updates' $updates
    Write-Pair 'Installed in' $(if ((Get-Text $configuration 'InstallationPath') -ne '') { Get-Text $configuration 'InstallationPath' } else { 'not recorded' })
    Write-Pair 'Product IDs' (($releaseIds -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) -join ', ')
    Write-Output ''
    Write-Output 'Products, as the list of installed programs names them:'
    if ($clickToRunProducts.Count -eq 0) {
        Write-Output '  none is listed'
    } else {
        $clickToRunProducts | Sort-Object -Property Name | ForEach-Object { Write-Output ('  {0}' -f $_.Name) }
    }
    Write-Output ''
    $first = if ($clickToRunProducts.Count -gt 0) { @($clickToRunProducts | Sort-Object -Property Name)[0].Name } else { 'Office (Click-to-Run)' }
    $summary += '{0} version {1}, {2}, {3}, updates {4}' -f $first, $version, $bits, $channel, ($updates -replace ' \(.*$', '')
    $configuration.Close()
} elseif ($null -ne $configuration) {
    $configuration.Close()
}

if ($msiOffice.Count -gt 0) {
    Write-Output '== Office installed with Windows Installer (MSI) =='
    Write-Table ($msiOffice | Sort-Object -Property Name, Version, Bits)
    Write-Output ''
    Write-Output 'These editions are updated by Windows Update (Microsoft Update), not by Click-to-Run.'
    Write-Output ''
    $summary += 'MSI editions: {0}' -f (($msiOffice | Sort-Object -Property Name | ForEach-Object { '{0} {1}' -f $_.Name, $_.Version }) -join ', ')
}

if ($summary.Count -eq 0) {
    Write-Output 'Result: does not apply: no Microsoft 365 Apps or Office is installed on this computer.'
    exit 0
}
Write-Output ('Result: {0}.' -f ($summary -join '; '))
exit 0
