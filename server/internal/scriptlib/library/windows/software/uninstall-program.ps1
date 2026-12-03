<#
.SYNOPSIS
Uninstalls one program, named exactly as "Installed software" lists it, silently.

.DESCRIPTION
EasyRMM built-in script win.software.uninstall. Changes the computer: the one program is uninstalled, a Windows
Installer package with msiexec and any other program with the quiet uninstall command it registered. Nothing is
restarted. A program that has no quiet uninstall command, or that is installed for one user only, is refused.
With -WhatIf it only says which program it would uninstall and with which command.
Exit code 0: the program was uninstalled, or would be. Exit code 1: no program, or more than one, has the name; or
the program was not uninstalled.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name = '',

    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'
$maxWaitMinutes = 25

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

function Open-Root {
    param([string]$Hive, [string]$View)
    [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive, [Microsoft.Win32.RegistryView]$View)
}

function Get-ProgramsBelow {
    param([string]$Hive, [string]$View, [string]$SubKey, [string]$For, [string]$Bits)
    $root = Open-Root $Hive $View
    try {
        $uninstall = $root.OpenSubKey($SubKey)
        if ($null -eq $uninstall) { return }
        try {
            foreach ($id in $uninstall.GetSubKeyNames()) {
                $key = $null
                try { $key = $uninstall.OpenSubKey($id) } catch { $key = $null }
                if ($null -eq $key) { continue }
                try {
                    $display = Get-Text $key 'DisplayName'
                    if ($display -eq '') { continue }
                    # The same programs that "Installed software" lists: no parts of Windows or of other programs, no updates.
                    if ((Get-Text $key 'SystemComponent') -eq '1') { continue }
                    if ((Get-Text $key 'ParentKeyName') -ne '' -or (Get-Text $key 'ParentDisplayName') -ne '') { continue }
                    if (@('Update', 'Hotfix', 'Security Update') -contains (Get-Text $key 'ReleaseType')) { continue }
                    $isMsi = (Get-Text $key 'WindowsInstaller') -eq '1'
                    $command = Get-Text $key 'UninstallString'
                    if (-not $isMsi -and $command -eq '') { continue }
                    $version = Get-Text $key 'DisplayVersion'
                    $publisher = Get-Text $key 'Publisher'
                    [pscustomobject]@{
                        Name      = $display
                        Version   = if ($version -ne '') { $version } else { '-' }
                        Publisher = if ($publisher -ne '') { $publisher } else { '-' }
                        For       = $For
                        Bits      = $Bits
                        Hive      = $Hive
                        View      = $View
                        Path      = $SubKey + '\' + $id
                        Id        = $id
                        IsMsi     = $isMsi
                        Command   = $command
                        Quiet     = Get-Text $key 'QuietUninstallString'
                    }
                } finally {
                    $key.Close()
                }
            }
        } finally {
            $uninstall.Close()
        }
    } finally {
        $root.Close()
    }
}

function Test-Listed {
    param($Program)
    $root = Open-Root $Program.Hive $Program.View
    try {
        $key = $root.OpenSubKey($Program.Path)
        if ($null -eq $key) { return $false }
        try { return (Get-Text $key 'DisplayName') -ne '' } finally { $key.Close() }
    } finally {
        $root.Close()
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

function Resolve-Program {
    param([string]$Program)
    # A full path to a file, or the bare name of a program of Windows itself (msiexec.exe, rundll32.exe).
    $system = Join-Path $env:SystemRoot 'System32'
    try {
        if ([IO.Path]::IsPathRooted($Program)) {
            if (Test-Path -LiteralPath $Program -PathType Leaf) { return $Program }
            return $null
        }
        if ($Program -notmatch '[\\/]' -and (Test-Path -LiteralPath (Join-Path $system $Program) -PathType Leaf)) {
            return (Join-Path $system $Program)
        }
    } catch {
        return $null
    }
    $null
}

function Split-CommandLine {
    param([string]$CommandLine)
    # An uninstall command is one line, as Windows keeps it: the program, in quotes when its path has spaces, then
    # its arguments, which are passed on exactly as they are.
    $text = $CommandLine.Trim()
    if ($text.StartsWith('"')) {
        $close = $text.IndexOf('"', 1)
        if ($close -lt 2) { return $null }
        $program = Resolve-Program $text.Substring(1, $close - 1)
        if ($null -eq $program) { return $null }
        return [pscustomobject]@{ Program = $program; Arguments = $text.Substring($close + 1).Trim() }
    }
    # Not in quotes: the program ends at the first ".exe" that makes the name of a file.
    foreach ($match in [regex]::Matches($text, '(?i)\.exe(?=\s|$)')) {
        $program = Resolve-Program $text.Substring(0, $match.Index + 4)
        if ($null -ne $program) {
            return [pscustomobject]@{ Program = $program; Arguments = $text.Substring($match.Index + 4).Trim() }
        }
    }
    $null
}

function Get-MsiMeaning {
    param([int]$Code)
    $known = @{
        1602 = 'the removal was cancelled'
        1603 = 'Windows Installer reported a fatal error during the removal'
        1605 = 'Windows Installer does not know this product for the machine'
        1612 = 'the installation source of the product is not available'
        1618 = 'another installation is in progress; try again later'
        1619 = 'the product''s installer package could not be opened'
        1625 = 'a policy forbids this'
        1638 = 'another version of the product is installed'
        1639 = 'Windows Installer did not accept the command'
        1925 = 'the rights are not sufficient'
    }
    if ($known.ContainsKey($Code)) { return '{0} (msiexec exit code {1})' -f $known[$Code], $Code }
    'msiexec exit code {0}' -f $Code
}

# The arguments are only ever compared with what the registry holds; they are never handed to a program.
if ($Name.Trim() -eq '' -or $Name.Length -gt 200 -or $Version.Length -gt 100) {
    Write-Output 'Result: nothing was uninstalled: -Name is required, the exact name as "Installed software" lists it (and -Version, when two versions have the name).'
    exit 1
}
$Name = $Name.Trim()
$Version = $Version.Trim()

$uninstallKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$uninstallKey32 = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
$programs = @()
if ([Environment]::Is64BitOperatingSystem) {
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Registry64' $uninstallKey 'machine' '64-bit')
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Registry32' $uninstallKey 'machine' '32-bit')
} else {
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Default' $uninstallKey 'machine' '32-bit')
}
$users = Open-Root 'Users' 'Default'
$loaded = @($users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-\d+(-\d+)+$' })
$users.Close()
foreach ($sid in $loaded) {
    $account = Get-AccountName $sid
    $programs += @(Get-ProgramsBelow 'Users' 'Default' ($sid + '\' + $uninstallKey) $account '-')
    $programs += @(Get-ProgramsBelow 'Users' 'Default' ($sid + '\' + $uninstallKey32) $account '32-bit')
}

$columns = 'Name', 'Version', 'Publisher', 'For', 'Bits'
$named = @($programs | Where-Object { $_.Name -eq $Name })
$matching = @($named | Where-Object { $Version -eq '' -or $_.Version -eq $Version })
$asked = if ($Version -ne '') { '"{0}" in version "{1}"' -f $Name, $Version } else { '"{0}"' -f $Name }

if ($matching.Count -eq 0) {
    $near = @($programs | Where-Object { $_.Name.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 } | Sort-Object -Property Name, Version)
    if ($near.Count -gt 0) {
        Write-Output '== Installed programs with that text in the name =='
        Write-Table ($near | Select-Object -First 20 -Property $columns)
        if ($near.Count -gt 20) { Write-Output ('... and {0} more.' -f ($near.Count - 20)) }
        Write-Output ''
    }
    Write-Output ('Result: nothing was uninstalled: no installed program is named exactly {0}; programs with that text in the name: {1}.' -f $asked, $near.Count)
    exit 1
}
if ($matching.Count -gt 1) {
    Write-Output '== Installed programs with that name =='
    Write-Table ($matching | Sort-Object -Property Version, For, Bits | Select-Object -Property $columns)
    Write-Output ''
    $versions = @($matching | ForEach-Object { $_.Version } | Sort-Object -Unique)
    $hint = if ($versions.Count -eq $matching.Count) { 'say which with -Version' } else { 'they cannot be told apart by name and version, so this script will not choose' }
    Write-Output ('Result: nothing was uninstalled: {0} installed programs are named {1}; {2}.' -f $matching.Count, $asked, $hint)
    exit 1
}

$program = $matching[0]
$label = if ($program.Version -ne '-') { '{0} {1}' -f $program.Name, $program.Version } else { $program.Name }
Write-Output '== Program =='
Write-Output ('Name:       {0}' -f $program.Name)
Write-Output ('Version:    {0}' -f $program.Version)
Write-Output ('Publisher:  {0}' -f $program.Publisher)
if ($program.For -eq 'machine') {
    Write-Output ('Installed:  for the machine ({0} side of the registry)' -f $program.Bits)
} else {
    Write-Output ('Installed:  for the user {0} only' -f $program.For)
}

# EasyRMM's own agents (the EasyRMM Agent, the EasyPatch agent and the remote-access Mesh agent) are not removed from
# within a job that one of them runs.
$ownText = '{0} {1} {2} {3}' -f $program.Name, $program.Publisher, $program.Command, $program.Quiet
if ($program.Name -match '(?i)^(EasyRMM|EasyPatch)' -or $program.Publisher -match '(?i)^(EasyRMM|EasyPatch)' -or $program.Name -match '(?i)^Mesh ?(Central |Agent)' -or $ownText -match '(?i)(EasyRMM|EasyPatch|MeshAgent|Mesh Agent)') {
    Write-Output ''
    Write-Output ('Result: nothing was uninstalled: {0} is part of EasyRMM itself and is not removed by a script; remove the agent from the EasyRMM console.' -f $program.Name)
    exit 1
}
# A program in a user's own registry is uninstalled by that user: its command is the user's to write, and this script
# runs as SYSTEM.
if ($program.For -ne 'machine') {
    Write-Output ''
    Write-Output ('Result: nothing was uninstalled: {0} is installed for the user {1} only, and has to be uninstalled as that user.' -f $label, $program.For)
    exit 1
}

# How it is removed: a Windows Installer product by its product code, anything else by its own quiet command.
$guid = '^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$'
$viaMsi = $program.Id -match $guid -and ($program.IsMsi -or $program.Command -match ('(?i)^\s*"?(\S*\\)?msiexec(\.exe)?"?\s+/[ix]\s*' + [regex]::Escape($program.Id) + '\s*$'))
if ($viaMsi) {
    $file = Join-Path $env:SystemRoot 'System32\msiexec.exe'
    $arguments = @('/x', $program.Id, '/qn', '/norestart')
    Write-Output ('Kind:       Windows Installer package {0}' -f $program.Id)
    Write-Output ('Command:    msiexec.exe {0}' -f ($arguments -join ' '))
} else {
    Write-Output 'Kind:       a program with its own uninstaller'
    if ($program.Quiet -eq '') {
        Write-Output ('Command:    {0}' -f $program.Command)
        Write-Output ''
        Write-Output ('Result: nothing was uninstalled: {0} has registered no quiet uninstall command, so its uninstaller would wait for a person. The command above is the one it has.' -f $label)
        exit 1
    }
    Write-Output ('Command:    {0}' -f $program.Quiet)
    $parts = Split-CommandLine $program.Quiet
    if ($null -eq $parts) {
        Write-Output ''
        Write-Output ('Result: nothing was uninstalled: the quiet uninstall command of {0} does not start with a program that exists.' -f $label)
        exit 1
    }
    $file = $parts.Program
    $arguments = $parts.Arguments
}
Write-Output ''

if (-not $PSCmdlet.ShouldProcess($label, 'uninstall')) {
    Write-Output ('Result: nothing was changed (dry run): {0} would be uninstalled with the command above.' -f $label)
    exit 0
}

$started = @{ FilePath = $file; PassThru = $true; WindowStyle = 'Hidden' }
if ("$arguments" -ne '') { $started.ArgumentList = $arguments }
try {
    $process = Start-Process @started
} catch {
    Write-Output ('Result: {0} was not uninstalled: the command could not be started: {1}' -f $label, $_.Exception.Message)
    exit 1
}
# Read the handle now: without it the exit code of a process that has ended is not kept.
$null = $process.Handle
if (-not $process.WaitForExit($maxWaitMinutes * 60 * 1000)) {
    Write-Output ('Result: {0} was not uninstalled in {1} minutes: its uninstaller is still running and was left to run. Look at the computer.' -f $label, $maxWaitMinutes)
    exit 1
}
$exit = $process.ExitCode
Write-Output ('The command ended with exit code {0}.' -f $exit)

# An uninstaller may hand over to a copy of itself and end at once: give the program two minutes to leave the list.
$deadline = (Get-Date).AddSeconds($(if ($viaMsi) { 10 } else { 120 }))
while ((Test-Listed $program) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
$listed = Test-Listed $program

if ($viaMsi) {
    # 3010 and 1641: done, and a restart is needed to finish (1641: Windows Installer starts it itself).
    if ($exit -ne 0 -and $exit -ne 3010 -and $exit -ne 1641) {
        Write-Output ('Result: {0} was not uninstalled: {1}.' -f $label, (Get-MsiMeaning $exit))
        exit 1
    }
    if ($listed) {
        Write-Output ('Result: msiexec reported that {0} was uninstalled, but it is still in the list of installed programs: check the computer.' -f $label)
        exit 1
    }
    $restart = if ($exit -eq 3010) { ' A restart is needed to finish the removal.' } elseif ($exit -eq 1641) { ' Windows Installer is restarting the computer to finish.' } else { '' }
    Write-Output ('Result: {0} was uninstalled.{1}' -f $label, $restart)
    exit 0
}
if ($listed) {
    Write-Output ('Result: {0} was not uninstalled: its uninstaller ended with exit code {1}, and the program is still in the list of installed programs.' -f $label, $exit)
    exit 1
}
$restart = if ($exit -eq 3010 -or $exit -eq 1641) { ' A restart is needed to finish the removal.' } else { '' }
Write-Output ('Result: {0} was uninstalled (its uninstaller ended with exit code {1}).{2}' -f $label, $exit, $restart)
exit 0
