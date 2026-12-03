<#
.SYNOPSIS
Uninstalls one package with winget, by its exact ID, silently.

.DESCRIPTION
EasyRMM built-in script win.software.winget-uninstall. Changes the computer: the one package is uninstalled.
A package that winget does not list as installed is left as it is, which counts as done when the winget source
knows the ID. With -WhatIf it only says what it would uninstall.
Exit code 0: the package is not installed any more, was not installed, or would be uninstalled.
Exit code 1: the uninstall did not happen, or the ID is not one the winget source has.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Id = ''
)

$ErrorActionPreference = 'Stop'

# The argument is data for winget: only what a package ID is made of gets that far.
if ($Id.Length -gt 128 -or $Id -notmatch '\A[A-Za-z0-9][A-Za-z0-9+_-]*(\.[A-Za-z0-9+_-]+){1,7}\z') {
    Write-Output 'Result: nothing was uninstalled: -Id must be the exact winget package ID, such as 7zip.7zip (letters, digits, + _ - and dots).'
    exit 1
}
# EasyRMM's own agents (the EasyRMM Agent, the EasyPatch agent, the remote-access Mesh agent) are not removed by a job.
if ($Id -match '(?i)(EasyRMM|EasyPatch|MeshAgent|MeshCentral)') {
    Write-Output ('Result: nothing was uninstalled: {0} is part of EasyRMM itself; remove the agent from the EasyRMM console.' -f $Id)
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

function Get-InstalledVersion {
    # The version winget lists as installed for the package, '' when it lists none. winget prints a header, a line of
    # dashes and a row per package, in columns padded with spaces: Name, Id, Version. The header's words are in the
    # computer's language, so the table is read by its shape.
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
            return $row.Substring($starts[2], $end - $starts[2]).Trim()
        }
        break
    }
    ''
}

function Get-WingetMeaning {
    param([int]$Code)
    $hex = '0x{0:X8}' -f $Code
    $known = @{
        '0x8A150014' = 'no package was found'
        '0x8A150016' = 'more than one package matches'
        '0x8A150019' = 'winget wants administrator rights'
        '0x8A15002F' = 'the program has not recorded how it is uninstalled'
        '0x8A150030' = 'the program''s uninstaller failed'
        '0x8A15003A' = 'Group Policy blocks winget'
        '0x8A150045' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150046' = 'the source agreements were not accepted'
        '0x8A15004B' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A15006D' = 'a service winget needs is busy or unavailable; try again later'
        '0x8A150101' = 'the program is running; close it and run this again'
        '0x8A150102' = 'another installation is in progress; try again later'
        '0x8A150103' = 'a file is in use; close the program and run this again'
        '0x8A150108' = 'the uninstaller failed with an error of its own'
        '0x8A15010C' = 'the uninstall was cancelled'
        '0x8A15010F' = 'a policy of the organization prevents it'
        '0x8A150111' = 'the program is in use by another program'
        '0x8A150115' = 'the uninstaller failed with an error of its own'
        '0xC0000135' = 'a library that winget needs was not found (the Visual C++ runtime)'
    }
    if ($known.ContainsKey($hex)) { return '{0} (winget exit code {1})' -f $known[$hex], $hex }
    'winget exit code {0}; what winget said is above' -f $hex
}

$script:Winget = Find-Winget
if ($null -eq $script:Winget) {
    Write-Output 'Result: nothing was uninstalled: winget (App Installer) is not on this computer.'
    exit 1
}
Add-WingetRuntimePath
$versionLines = @(Invoke-Winget @('--version'))
if ($script:NativeExit -ne 0) {
    Write-Output ('Program: {0}' -f $script:Winget)
    $versionLines | ForEach-Object { Write-Output $_ }
    Write-Output ('Result: nothing was uninstalled: winget does not start as the SYSTEM account: {0}.' -f (Get-WingetMeaning $script:NativeExit))
    exit 1
}
Write-Output ('winget {0}' -f ($versionLines -join ' '))
Write-Output ''

$installed = Get-InstalledVersion
if ($installed -eq '') {
    # 0x8A150014: winget lists no such package as installed.
    if ($script:ListExit -ne 0 -and $script:ListExit -ne 0x8A150014) {
        Write-Output ('Result: nothing was uninstalled: winget could not say what is installed: {0}.' -f (Get-WingetMeaning $script:ListExit))
        exit 1
    }
    # Not installed is only good news when the ID is a real one: a mistyped ID must not pass for a clean computer.
    $found = @(Invoke-Winget @('show', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity'))
    if ($script:NativeExit -eq 0x8A150014) {
        Write-Output ('Result: nothing was uninstalled: the winget source has no package with the exact ID {0}. IDs are exact, capitals included.' -f $Id)
        exit 1
    }
    if ($script:NativeExit -ne 0) {
        $found | Select-Object -First 5 | ForEach-Object { Write-Output $_ }
        Write-Output ('Result: nothing was uninstalled: winget could not look up {0}: {1}.' -f $Id, (Get-WingetMeaning $script:NativeExit))
        exit 1
    }
    Write-Output ('Result: {0} is not installed, as far as winget sees as SYSTEM; nothing was changed.' -f $Id)
    exit 0
}
Write-Output ('Installed:  {0} version {1}' -f $Id, $installed)
Write-Output ''

if (-not $PSCmdlet.ShouldProcess(('{0} version {1}' -f $Id, $installed), 'uninstall with winget')) {
    Write-Output ('Result: nothing was changed (dry run): winget would uninstall {0} version {1}.' -f $Id, $installed)
    exit 0
}

Write-Output '== winget uninstall =='
$output = @(Invoke-Winget @('uninstall', '--id', $Id, '--exact', '--source', 'winget', '--silent', '--accept-source-agreements', '--disable-interactivity') -Seconds 1200 -Change)
$exit = $script:NativeExit
$output | ForEach-Object { Write-Output $_ }
Write-Output ''

# 0x8A150109: done, a restart finishes it. 0x8A15010B: done, and the uninstaller restarts the computer itself.
$restart = ''
if ($exit -eq 0x8A150109) { $restart = ' A restart is needed to finish the removal.' }
if ($exit -eq 0x8A15010B) { $restart = ' The uninstaller said that it restarts the computer to finish.' }
if ($exit -eq 0 -or $restart -ne '') {
    $still = Get-InstalledVersion
    if ($still -ne '') {
        Write-Output ('Result: winget reported that {0} was uninstalled, but still lists version {1} as installed: check the computer.{2}' -f $Id, $still, $restart)
        exit 1
    }
    Write-Output ('Result: {0} version {1} was uninstalled.{2}' -f $Id, $installed, $restart)
    exit 0
}
Write-Output ('Result: {0} was not uninstalled: {1}.' -f $Id, (Get-WingetMeaning $exit))
exit 1
