<#
.SYNOPSIS
Lists the programs installed on this computer: for the machine and for each user whose registry is loaded.

.DESCRIPTION
EasyRMM built-in script win.software.installed. Read-only.
It reads the Uninstall registry keys, which is the list that "Installed apps" and "Programs and Features" show,
and leaves out system components and updates as they do. It never asks Windows Installer for its products.
Exit code 0 always, unless the registry cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(0, 100)]
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'
$maxRows = 1000

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Text {
    param($Key, [string]$ValueName)
    $value = $Key.GetValue($ValueName, $null)
    if ($null -eq $value) { return '' }
    (("$value") -replace '[\x00-\x1f]', ' ').Trim()
}

function ConvertTo-InstallDate {
    param([string]$Text)
    # Installers record the day as yyyyMMdd. Anything else is not a date to trust.
    $day = [datetime]::MinValue
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    if ([datetime]::TryParseExact($Text, 'yyyyMMdd', $invariant, [Globalization.DateTimeStyles]::None, [ref]$day)) {
        return $day.ToString('yyyy-MM-dd')
    }
    '-'
}

function Get-ProgramsBelow {
    param($Root, [string]$SubKey, [string]$For, [string]$Bits)
    $uninstall = $Root.OpenSubKey($SubKey)
    if ($null -eq $uninstall) { return }
    try {
        foreach ($id in $uninstall.GetSubKeyNames()) {
            $key = $null
            try { $key = $uninstall.OpenSubKey($id) } catch { $key = $null }
            if ($null -eq $key) { continue }
            try {
                $display = Get-Text $key 'DisplayName'
                if ($display -eq '') { continue }
                # What "Programs and Features" hides: parts of Windows and of other programs, and updates.
                if ((Get-Text $key 'SystemComponent') -eq '1') { continue }
                if ((Get-Text $key 'ParentKeyName') -ne '' -or (Get-Text $key 'ParentDisplayName') -ne '') { continue }
                if (@('Update', 'Hotfix', 'Security Update') -contains (Get-Text $key 'ReleaseType')) { continue }
                $isMsi = (Get-Text $key 'WindowsInstaller') -eq '1'
                if (-not $isMsi -and (Get-Text $key 'UninstallString') -eq '') { continue }
                $version = Get-Text $key 'DisplayVersion'
                $publisher = Get-Text $key 'Publisher'
                [pscustomobject]@{
                    Name      = $display
                    Version   = if ($version -ne '') { $version } else { '-' }
                    Publisher = if ($publisher -ne '') { $publisher } else { '-' }
                    Installed = ConvertTo-InstallDate (Get-Text $key 'InstallDate')
                    For       = $For
                    Bits      = $Bits
                }
            } finally {
                $key.Close()
            }
        }
    } finally {
        $uninstall.Close()
    }
}

function Get-AccountName {
    param([string]$Sid)
    try {
        (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

$uninstallKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$uninstallKey32 = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
$programs = @()

# The machine's programs, in both views of the registry whatever this process is.
if ([Environment]::Is64BitOperatingSystem) {
    $machine64 = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    $machine32 = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
    $programs += @(Get-ProgramsBelow $machine64 $uninstallKey 'machine' '64-bit')
    $programs += @(Get-ProgramsBelow $machine32 $uninstallKey 'machine' '32-bit')
    $machine64.Close()
    $machine32.Close()
} else {
    $machine = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Default)
    $programs += @(Get-ProgramsBelow $machine $uninstallKey 'machine' '32-bit')
    $machine.Close()
}

# Each user whose registry is loaded: the signed-in users, and the service accounts.
$users = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Default)
$loaded = @($users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-\d+(-\d+)+$' })
foreach ($sid in $loaded) {
    $account = Get-AccountName $sid
    # A user's own registry does not say whether a program is 32- or 64-bit.
    $programs += @(Get-ProgramsBelow $users ($sid + '\' + $uninstallKey) $account '-')
    $programs += @(Get-ProgramsBelow $users ($sid + '\' + $uninstallKey32) $account '32-bit')
}
$users.Close()

# Users with a profile here whose registry is not loaded cannot be read without loading it, which this script does not do.
$notLoaded = @()
$profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
foreach ($profileKey in @(Get-ChildItem -Path $profileList -ErrorAction SilentlyContinue)) {
    $sid = $profileKey.PSChildName
    if ($sid -notmatch '^S-1-(5-21|12-1)-\d+(-\d+)+$' -or $loaded -contains $sid) { continue }
    $notLoaded += Get-AccountName $sid
}

$total = $programs.Count
$forUsers = @($programs | Where-Object { $_.For -ne 'machine' }).Count
if ($Name -ne '') {
    $programs = @($programs | Where-Object { $_.Name.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    Write-Output ('== Installed software with "{0}" in the name ==' -f $Name)
} else {
    Write-Output '== Installed software =='
}
$programs = @($programs | Sort-Object -Property Name, Version, For, Bits)

if ($programs.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($programs | Select-Object -First $maxRows)
    if ($programs.Count -gt $maxRows) {
        Write-Output ('... and {0} more, not shown.' -f ($programs.Count - $maxRows))
    }
}
Write-Output ''
if ($programs.Count -gt 0) {
    Write-Output 'Bits is the side of the registry the installer wrote to: a 32-bit installer may have installed a 64-bit program.'
    if (@($programs | Where-Object { $_.Bits -eq '-' }).Count -gt 0) {
        Write-Output 'Bits "-": a user''s own registry does not record it.'
    }
}
if ($notLoaded.Count -gt 0) {
    Write-Output ('Not signed in, so programs installed only for them are not listed: {0}.' -f ($notLoaded -join ', '))
}

if ($Name -ne '') {
    if ($programs.Count -eq 0) {
        Write-Output ('Result: no installed program has "{0}" in its name ({1} programs looked at).' -f $Name, $total)
    } else {
        Write-Output ('Result: "{0}" is in the name of {1} of the {2} installed programs.' -f $Name, $programs.Count, $total)
    }
} else {
    Write-Output ('Result: {0} programs are installed: {1} for the machine, {2} for one user only.' -f $total, ($total - $forUsers), $forUsers)
}
exit 0
