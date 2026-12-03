<#
.SYNOPSIS
Lists the network printers each signed-in user has connected, each user's default printer, and the printer connections made for every user.

.DESCRIPTION
EasyRMM built-in script win.printing.user-printers. Read-only.
A printer that a user connects to on a print server belongs to that user alone and is invisible to everyone else,
including the account this script runs as. The script reads each user's own settings from the registry instead,
which is possible for the users who are signed in.
Exit code 0: the printers were listed, also when there are none. Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A connection is a registry key named ",,server,printer", which stands for \\server\printer.
function ConvertFrom-ConnectionKey {
    param([string]$KeyName)
    $KeyName -replace ',', '\'
}

# The users whose settings are loaded: accounts of this computer or a domain (S-1-5-21-...) and of Microsoft Entra
# (S-1-12-1-...). The keys ending in _Classes are part of the same users.
$sids = @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' | ForEach-Object { $_.PSChildName } | Where-Object { $_ -match '^S-1-(5-21|12-1)-[\d-]+$' } | Sort-Object)

$users = @()
$connections = @()
foreach ($sid in $sids) {
    $user = $sid
    try {
        $user = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $user = $sid + ' (no account name)'
    }
    $root = 'Registry::HKEY_USERS\' + $sid

    # The default printer is the first part of "printer,winspool,port".
    $default = ''
    $chosenBy = 'not set'
    $windows = Get-ItemProperty -LiteralPath ($root + '\Software\Microsoft\Windows NT\CurrentVersion\Windows') -ErrorAction SilentlyContinue
    if ($null -ne $windows) {
        $default = "$($windows.Device)".Split(',')[0]
        # 1: the user picks the default. 0: Windows makes the printer last used the default.
        if ("$($windows.LegacyDefaultPrinterMode)" -eq '1') { $chosenBy = 'the user' }
        if ("$($windows.LegacyDefaultPrinterMode)" -eq '0') { $chosenBy = 'Windows (the printer last used)' }
    }

    $own = @(Get-ChildItem -LiteralPath ($root + '\Printers\Connections') -ErrorAction SilentlyContinue | ForEach-Object { ConvertFrom-ConnectionKey $_.PSChildName } | Sort-Object)
    foreach ($printer in $own) {
        $connections += [pscustomobject]@{
            User    = $user
            Printer = $printer
            Default = if ($printer -eq $default) { 'yes' } else { 'no' }
        }
    }
    $users += [pscustomobject]@{
        User                 = $user
        'Default printer'    = if ($default -ne '') { $default } else { 'none' }
        'Default chosen by'  = $chosenBy
        'Connected printers' = $own.Count
    }
}

Write-Output '== Signed-in users =='
if ($users.Count -eq 0) {
    Write-Output 'Nobody is signed in.'
} else {
    Write-Table $users
    Write-Output 'Signed in means here that Windows has the user''s settings loaded: at the screen, over Remote Desktop, or for a program that runs as the user.'
}
Write-Output ''

Write-Output '== Network printers the users have connected =='
if ($connections.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table $connections
}
Write-Output ''

# Connections made for the computer, which every user gets at sign-in (deployed by Group Policy or by an administrator).
Write-Output '== Printer connections made for every user of this computer =='
$machine = @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Connections' -ErrorAction SilentlyContinue | ForEach-Object { ConvertFrom-ConnectionKey $_.PSChildName } | Sort-Object)
if ($machine.Count -eq 0) {
    Write-Output 'None.'
} else {
    $machine | ForEach-Object { Write-Output $_ }
}
Write-Output ''

# Whose settings could not be read: users with a profile here who are not signed in.
$away = @(Get-CimInstance -ClassName Win32_UserProfile -Filter 'Special = False' | Where-Object { $sids -notcontains $_.SID })
if ($away.Count -gt 0) {
    Write-Output ('Not signed in, so their printers cannot be read (by profile folder): {0}' -f (($away | ForEach-Object { Split-Path -Path $_.LocalPath -Leaf }) -join ', '))
}
Write-Output 'The printers of the computer itself, which every user also has, are listed by the script "Printers, drivers and ports".'
Write-Output ''

Write-Output ('Result: signed-in users: {0}; network printers they have connected: {1}; printer connections made for every user: {2}.' -f $users.Count, $connections.Count, $machine.Count)
exit 0
