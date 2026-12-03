<#
.SYNOPSIS
Upgrades one installed package to the newest version the winget source has, by its exact ID, silently.

.DESCRIPTION
EasyRMM built-in script win.software.winget-upgrade. Changes the computer: the one package is upgraded, with the
package's and the source's agreements accepted. Nothing else is upgraded: there is deliberately no "all".
With -WhatIf it only says from which version to which it would upgrade.
Exit code 0: the package was upgraded, is at the newest version already, or would be upgraded.
Exit code 1: it is not installed, or the upgrade did not happen.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Id = ''
)

$ErrorActionPreference = 'Stop'

# The argument is data for winget: only what a package ID is made of gets that far.
if ($Id.Length -gt 128 -or $Id -notmatch '\A[A-Za-z0-9][A-Za-z0-9+_-]*(\.[A-Za-z0-9+_-]+){1,7}\z') {
    Write-Output 'Result: nothing was upgraded: -Id must be the exact winget package ID, such as 7zip.7zip (letters, digits, + _ - and dots).'
    exit 1
}

function Invoke-Native {
    # Runs a program and gives back its output lines and, in $script:NativeExit, its exit code. The wait is bounded:
    # a question is stopped after $Seconds and the script ends with a Result line; a change (-Change) is left running,
    # because stopping an installer half-way is worse than waiting for it, and the script says so.
    param([string]$File, [string[]]$Arguments, [int]$Seconds = 120, [switch]$Change)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $File
    $info.Arguments = (@($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' ')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    # winget writes UTF-8 whatever the console's code page is: read it as that.
    $info.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $info.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $process = [System.Diagnostics.Process]::Start($info)
    $out = $process.StandardOutput.ReadToEndAsync()
    $err = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(1000 * $Seconds)) {
        $what = ($Arguments | Select-Object -First 1)
        if ($Change) {
            Write-Output ('Result: winget had not finished "{0}" after {1} minutes and was left running. Look at the computer; the outcome is not known.' -f $what, [math]::Round($Seconds / 60))
        } else {
            try { $process.Kill() } catch { $null = $_ }
            Write-Output ('Result: winget did not answer "{0}" in {1} seconds and was stopped. Nothing was changed; the winget source or the network may be unreachable.' -f $what, $Seconds)
        }
        exit 1
    }
    $process.WaitForExit()
    $script:NativeExit = $process.ExitCode
    [void]$out.Wait(10000)
    [void]$err.Wait(10000)
    $text = $out.Result + "`n" + $err.Result
    @($text -split "`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ -ne '' } | ForEach-Object { "$_" })
}

function Find-Winget {
    # winget is installed for each user. The SYSTEM account finds it in the App Installer package itself: the newest
    # one for this processor.
    $processor = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $script:PackageArchitecture = switch ($processor) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { 'x86' } }
    $programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $script:PackageRoot = Join-Path $programFiles 'WindowsApps'
    $pattern = '^Microsoft\.DesktopAppInstaller_(\d+(?:\.\d+){1,3})_' + $script:PackageArchitecture + '__8wekyb3d8bbwe$'
    $folders = @(Get-ChildItem -LiteralPath $script:PackageRoot -Directory -Filter 'Microsoft.DesktopAppInstaller_*' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match $pattern -and (Test-Path -LiteralPath (Join-Path $_.FullName 'winget.exe')) } |
            Sort-Object -Property { [version]($_.Name -replace $pattern, '$1') })
    if ($folders.Count -eq 0) { return $null }
    Join-Path $folders[-1].FullName 'winget.exe'
}

function Add-WingetRuntimePath {
    # Started by its file and not as a Store app, winget is not handed the Visual C++ runtime package it depends on.
    # Where the computer has no Visual C++ runtime of its own, that package's folder is put on the search path of this
    # run (and of nothing else).
    $pattern = '^Microsoft\.VCLibs\.140\.00\.UWPDesktop_(\d+(?:\.\d+){1,3})_' + $script:PackageArchitecture + '__8wekyb3d8bbwe$'
    $folders = @(Get-ChildItem -LiteralPath $script:PackageRoot -Directory -Filter 'Microsoft.VCLibs.140.00.UWPDesktop_*' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match $pattern } |
            Sort-Object -Property { [version]($_.Name -replace $pattern, '$1') })
    if ($folders.Count -gt 0) { $env:PATH = $env:PATH.TrimEnd(';') + ';' + $folders[-1].FullName }
}

function ConvertTo-PlainLine {
    param([string]$Line)
    # Characters that are not ASCII become question marks, two for a character that is two columns wide, so that the
    # columns of a table stay where they are.
    $plain = New-Object System.Text.StringBuilder
    foreach ($character in $Line.ToCharArray()) {
        $code = [int]$character
        if ($code -lt 0x20 -or ($code -ge 0x7f -and $code -lt 0xa0)) { continue }
        if ($code -le 0x7e) { [void]$plain.Append($character); continue }
        $wide = ($code -ge 0x1100 -and $code -le 0x115f) -or ($code -ge 0x2e80 -and $code -le 0xa4cf) -or
            ($code -ge 0xac00 -and $code -le 0xd7a3) -or ($code -ge 0xf900 -and $code -le 0xfaff) -or
            ($code -ge 0xfe30 -and $code -le 0xfe4f) -or ($code -ge 0xff00 -and $code -le 0xff60) -or
            ($code -ge 0xffe0 -and $code -le 0xffe6)
        [void]$plain.Append($(if ($wide) { '??' } else { '?' }))
    }
    $plain.ToString().TrimEnd()
}

# The block characters (U+2580 to U+259F) that a progress bar is drawn with.
$script:BlockCharacters = [char[]](0x2580..0x259f)

function Invoke-Winget {
    param([string[]]$Arguments, [int]$Seconds = 120, [switch]$Change)
    $lines = Invoke-Native $script:Winget $Arguments $Seconds -Change:$Change
    foreach ($line in $lines) {
        # A progress display rewrites its line: what was written last is what counts.
        $last = ($line -split "`r")[-1]
        # Left out: a progress bar (drawn with block characters), a spinner's strokes and empty lines.
        if ($last.IndexOfAny($script:BlockCharacters) -ge 0) { continue }
        $text = ConvertTo-PlainLine $last
        if ($text -match '^[\s\\|/-]*$' -and $text -notmatch '^-{10,}$') { continue }
        $text
    }
}

function Get-PackageState {
    # What winget lists for the package: the version installed ('' when it lists none) and, when the source has a
    # newer one, that version. winget prints a header, a line of dashes and a row per package, in columns padded with
    # spaces: Name, Id, Version and, only when there is a newer version, Available. The header's words are in the
    # computer's language, so the table is read by its shape.
    $state = [pscustomobject]@{ Installed = ''; Available = '' }
    $lines = @(Invoke-Winget @('list', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity'))
    $script:ListExit = $script:NativeExit
    for ($i = 1; $i -lt $lines.Count - 1; $i++) {
        if ($lines[$i] -notmatch '^-{10,}$') { continue }
        $starts = @([regex]::Matches($lines[$i - 1], '\S+') | ForEach-Object { $_.Index })
        if ($starts.Count -lt 3) { break }
        foreach ($row in $lines[($i + 1)..($lines.Count - 1)]) {
            if ($row.Length -le $starts[2]) { continue }
            if ($row.Substring($starts[1], $starts[2] - $starts[1]).Trim() -ne $Id) { continue }
            $end = if ($starts.Count -gt 3) { [math]::Min($starts[3], $row.Length) } else { $row.Length }
            $state.Installed = $row.Substring($starts[2], $end - $starts[2]).Trim()
            if ($starts.Count -gt 3 -and $row.Length -gt $starts[3]) {
                $end = if ($starts.Count -gt 4) { [math]::Min($starts[4], $row.Length) } else { $row.Length }
                $state.Available = $row.Substring($starts[3], $end - $starts[3]).Trim()
            }
            return $state
        }
        break
    }
    $state
}

function Get-WingetMeaning {
    param([int]$Code)
    $hex = '0x{0:X8}' -f $Code
    $known = @{
        '0x8A150006' = 'the installer could not be started'
        '0x8A150008' = 'the installer could not be downloaded'
        '0x8A150010' = 'the newer version has no installer that fits this computer and this installation'
        '0x8A150011' = 'the downloaded installer is not the file the package describes (its hash does not match)'
        '0x8A150014' = 'no package was found'
        '0x8A150016' = 'more than one package matches'
        '0x8A150019' = 'winget wants administrator rights'
        '0x8A15002D' = 'the installer failed the security check'
        '0x8A15003A' = 'Group Policy blocks winget'
        '0x8A150045' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150046' = 'the source agreements were not accepted'
        '0x8A15004B' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150050' = 'winget cannot tell which version is installed, so it will not upgrade it'
        '0x8A150056' = 'the installer refuses to run with administrator rights, so it cannot be run as SYSTEM'
        '0x8A150068' = 'the package is pinned in winget, which keeps it at its version'
        '0x8A15006D' = 'a service winget needs is busy or unavailable; try again later'
        '0x8A150101' = 'the program is running; close it and run this again'
        '0x8A150102' = 'another installation is in progress; try again later'
        '0x8A150103' = 'a file is in use; close the program and run this again'
        '0x8A150104' = 'something the package depends on is missing'
        '0x8A150105' = 'the disk is full'
        '0x8A150106' = 'there is not enough memory'
        '0x8A150107' = 'the installer needs the internet and did not reach it'
        '0x8A150108' = 'the installer failed with an error of its own'
        '0x8A15010A' = 'the computer must be restarted before this can be upgraded'
        '0x8A15010C' = 'the installation was cancelled'
        '0x8A15010E' = 'a higher version is already installed'
        '0x8A15010F' = 'a policy of the organization prevents the installation'
        '0x8A150110' = 'something the package depends on could not be installed'
        '0x8A150111' = 'the program is in use by another program'
        '0x8A150112' = 'the installer did not accept its parameters'
        '0x8A150113' = 'the package does not support this computer'
        '0x8A150114' = 'the installer cannot upgrade an installed version; uninstall the program and install it again'
        '0x8A150115' = 'the installer failed with an error of its own'
        '0xC0000135' = 'a library that winget needs was not found (the Visual C++ runtime)'
    }
    if ($known.ContainsKey($hex)) { return '{0} (winget exit code {1})' -f $known[$hex], $hex }
    'winget exit code {0}; what winget said is above' -f $hex
}

$script:Winget = Find-Winget
if ($null -eq $script:Winget) {
    Write-Output 'Result: nothing was upgraded: winget (App Installer) is not on this computer.'
    exit 1
}
Add-WingetRuntimePath
$versionLines = @(Invoke-Winget @('--version'))
if ($script:NativeExit -ne 0) {
    Write-Output ('Program: {0}' -f $script:Winget)
    $versionLines | ForEach-Object { Write-Output $_ }
    Write-Output ('Result: nothing was upgraded: winget does not start as the SYSTEM account: {0}.' -f (Get-WingetMeaning $script:NativeExit))
    exit 1
}
Write-Output ('winget {0}' -f ($versionLines -join ' '))
Write-Output ''

$before = Get-PackageState
if ($before.Installed -eq '') {
    # 0x8A150014: winget lists no such package as installed.
    if ($script:ListExit -ne 0 -and $script:ListExit -ne 0x8A150014) {
        Write-Output ('Result: nothing was upgraded: winget could not say what is installed: {0}.' -f (Get-WingetMeaning $script:ListExit))
        exit 1
    }
    Write-Output ('Result: nothing was upgraded: winget does not list {0} as installed. IDs are exact, capitals included; as SYSTEM, winget does not see what a user installed only for themselves.' -f $Id)
    exit 1
}
Write-Output ('Installed:  {0} version {1}' -f $Id, $before.Installed)
if ($before.Available -eq '') {
    Write-Output 'Available:  nothing newer'
    Write-Output ''
    Write-Output ('Result: {0} is at the newest version the winget source has ({1}); nothing was changed.' -f $Id, $before.Installed)
    exit 0
}
Write-Output ('Available:  version {0}' -f $before.Available)
Write-Output ''

if (-not $PSCmdlet.ShouldProcess($Id, 'upgrade with winget')) {
    Write-Output ('Result: nothing was changed (dry run): winget would upgrade {0} from version {1} to {2}.' -f $Id, $before.Installed, $before.Available)
    exit 0
}

Write-Output '== winget upgrade =='
$output = @(Invoke-Winget @('upgrade', '--id', $Id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') -Seconds 1200 -Change)
$exit = $script:NativeExit
$output | ForEach-Object { Write-Output $_ }
Write-Output ''

# 0x8A150109: done, a restart finishes it. 0x8A15010B: done, and the installer restarts the computer itself.
$restart = ''
if ($exit -eq 0x8A150109) { $restart = ' A restart is needed to finish the upgrade.' }
if ($exit -eq 0x8A15010B) { $restart = ' The installer said that it restarts the computer to finish.' }
if ($exit -eq 0 -or $restart -ne '') {
    $after = Get-PackageState
    if ($after.Installed -eq '' -or $after.Installed -eq $before.Installed) {
        Write-Output ('Result: winget reported that {0} was upgraded, but still lists version "{1}" as installed: check the computer.{2}' -f $Id, $after.Installed, $restart)
        exit 1
    }
    Write-Output ('Result: {0} was upgraded from version {1} to {2}.{3}' -f $Id, $before.Installed, $after.Installed, $restart)
    exit 0
}
# 0x8A15002B and 0x8A15004F: the source has nothing newer than what is installed.
if ($exit -eq 0x8A15002B -or $exit -eq 0x8A15004F) {
    Write-Output ('Result: {0} has no newer version that applies to this computer (installed: {1}); nothing was changed.' -f $Id, $before.Installed)
    exit 0
}
Write-Output ('Result: {0} was not upgraded: {1}.' -f $Id, (Get-WingetMeaning $exit))
exit 1
