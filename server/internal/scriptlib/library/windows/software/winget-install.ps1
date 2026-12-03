<#
.SYNOPSIS
Installs one package with winget, by its exact ID, silently and for the whole machine.

.DESCRIPTION
EasyRMM built-in script win.software.winget-install. Changes the computer: the package is installed for every user
from the winget source, with the package's and the source's agreements accepted. A package that winget already
lists as installed is left as it is. With -WhatIf it looks the package up and only says what it would do.
Exit code 0: the package is installed, now or already, or would be. Exit code 1: it was not installed.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Id = '',

    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'

# The arguments are data for winget: only what a package ID and a version are made of gets that far.
if ($Id.Length -gt 128 -or $Id -notmatch '\A[A-Za-z0-9][A-Za-z0-9+_-]*(\.[A-Za-z0-9+_-]+){1,7}\z') {
    Write-Output 'Result: nothing was installed: -Id must be the exact winget package ID, such as 7zip.7zip (letters, digits, + _ - and dots).'
    exit 1
}
if ($Version.Length -gt 64 -or $Version -notmatch '\A([A-Za-z0-9][A-Za-z0-9._+-]*)?\z') {
    Write-Output 'Result: nothing was installed: -Version must be a version number, such as 24.08 (letters, digits, . _ + -).'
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
        '0x8A150006' = 'the installer could not be started'
        '0x8A150008' = 'the installer could not be downloaded'
        '0x8A150010' = 'the package has no installer that fits this computer and installs for the whole machine'
        '0x8A150011' = 'the downloaded installer is not the file the package describes (its hash does not match)'
        '0x8A150014' = 'no package was found'
        '0x8A150016' = 'more than one package matches'
        '0x8A150019' = 'winget wants administrator rights'
        '0x8A15002D' = 'the installer failed the security check'
        '0x8A15003A' = 'Group Policy blocks winget'
        '0x8A150045' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150046' = 'the source agreements were not accepted'
        '0x8A15004B' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150056' = 'the installer refuses to run with administrator rights, so it cannot be installed as SYSTEM'
        '0x8A15006D' = 'a service winget needs is busy or unavailable; try again later'
        '0x8A150101' = 'the program is running; close it and run this again'
        '0x8A150102' = 'another installation is in progress; try again later'
        '0x8A150103' = 'a file is in use; close the program and run this again'
        '0x8A150104' = 'something the package depends on is missing'
        '0x8A150105' = 'the disk is full'
        '0x8A150106' = 'there is not enough memory'
        '0x8A150107' = 'the installer needs the internet and did not reach it'
        '0x8A150108' = 'the installer failed with an error of its own'
        '0x8A15010A' = 'the computer must be restarted before this can be installed'
        '0x8A15010C' = 'the installation was cancelled'
        '0x8A15010F' = 'a policy of the organization prevents the installation'
        '0x8A150110' = 'something the package depends on could not be installed'
        '0x8A150111' = 'the program is in use by another program'
        '0x8A150112' = 'the installer did not accept its parameters'
        '0x8A150113' = 'the package does not support this computer'
        '0x8A150115' = 'the installer failed with an error of its own'
        '0xC0000135' = 'a library that winget needs was not found (the Visual C++ runtime)'
    }
    if ($known.ContainsKey($hex)) { return '{0} (winget exit code {1})' -f $known[$hex], $hex }
    'winget exit code {0}; what winget said is above' -f $hex
}

function Test-SameVersion {
    param([string]$One, [string]$Other)
    # 24.08 and 24.08.00.0 are one version.
    ($One -replace '(\.0+)+$', '') -eq ($Other -replace '(\.0+)+$', '')
}

$wanted = if ($Version -ne '') { '{0} version {1}' -f $Id, $Version } else { $Id }

$script:Winget = Find-Winget
if ($null -eq $script:Winget) {
    Write-Output 'Result: nothing was installed: winget (App Installer) is not on this computer.'
    exit 1
}
Add-WingetRuntimePath
$versionLines = @(Invoke-Winget @('--version'))
if ($script:NativeExit -ne 0) {
    Write-Output ('Program: {0}' -f $script:Winget)
    $versionLines | ForEach-Object { Write-Output $_ }
    Write-Output ('Result: nothing was installed: winget does not start as the SYSTEM account: {0}.' -f (Get-WingetMeaning $script:NativeExit))
    exit 1
}
Write-Output ('winget {0}' -f ($versionLines -join ' '))
Write-Output ''

# Is it there already?
$installed = Get-InstalledVersion
if ($installed -ne '') {
    Write-Output ('{0} is installed: version {1}.' -f $Id, $installed)
    if ($Version -ne '' -and -not (Test-SameVersion $installed $Version)) {
        Write-Output ('Result: nothing was changed: {0} is installed in version {1}, not {2}. Upgrade it, or uninstall it first.' -f $Id, $installed, $Version)
        exit 1
    }
    Write-Output ('Result: {0} is already installed (version {1}); nothing was changed.' -f $Id, $installed)
    exit 0
}
# 0x8A150014: winget lists no such package as installed.
if ($script:ListExit -ne 0 -and $script:ListExit -ne 0x8A150014) {
    Write-Output ('Result: nothing was installed: winget could not say what is installed: {0}.' -f (Get-WingetMeaning $script:ListExit))
    exit 1
}

# Does the source have it?
$show = @('show', '--id', $Id, '--exact', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity')
if ($Version -ne '') { $show += @('--version', $Version) }
$found = @(Invoke-Winget $show)
if ($script:NativeExit -ne 0) {
    $found | Select-Object -First 5 | ForEach-Object { Write-Output $_ }
    Write-Output ''
    if ($script:NativeExit -eq 0x8A150014 -or $script:NativeExit -eq 0x8A150017) {
        # 0x8A150014 and 0x8A150017: no package, or no such version of it.
        Write-Output ('Result: nothing was installed: the winget source has no package with the exact ID {0}. IDs are exact, capitals included.' -f $wanted)
    } else {
        Write-Output ('Result: nothing was installed: winget could not look up {0}: {1}.' -f $wanted, (Get-WingetMeaning $script:NativeExit))
    }
    exit 1
}
Write-Output '== Package =='
# The first two lines name the package and its version; the rest is its description.
$found | Select-Object -First 2 | ForEach-Object { Write-Output $_ }
Write-Output ''

if (-not $PSCmdlet.ShouldProcess($wanted, 'install with winget for the whole machine')) {
    Write-Output ('Result: nothing was changed (dry run): winget would install {0} for the whole machine.' -f $wanted)
    exit 0
}

$install = @('install', '--id', $Id, '--exact', '--source', 'winget', '--scope', 'machine', '--silent',
    '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
if ($Version -ne '') { $install += @('--version', $Version) }
Write-Output '== winget install =='
$output = @(Invoke-Winget $install -Seconds 1200 -Change)
$exit = $script:NativeExit
$output | ForEach-Object { Write-Output $_ }
Write-Output ''

# 0x8A150109: installed, a restart finishes it. 0x8A15010B: installed, and the installer restarts the computer itself.
$restart = ''
if ($exit -eq 0x8A150109) { $restart = ' A restart is needed to finish the installation.' }
if ($exit -eq 0x8A15010B) { $restart = ' The installer said that it restarts the computer to finish.' }
if ($exit -eq 0 -or $restart -ne '') {
    $installed = Get-InstalledVersion
    if ($installed -eq '') {
        Write-Output ('Result: winget reported that {0} was installed, but does not list it as installed afterwards: check the computer.{1}' -f $wanted, $restart)
        exit 1
    }
    Write-Output ('Result: {0} version {1} was installed for the whole machine.{2}' -f $Id, $installed, $restart)
    exit 0
}
# 0x8A150061, 0x8A15010D, 0x8A15010E: the package, or another version of it, is there already.
if (@(0x8A150061, 0x8A15010D, 0x8A15010E) -contains $exit) {
    if ($Version -eq '') {
        Write-Output ('Result: {0} is already installed, the installer found; nothing was changed.' -f $Id)
        exit 0
    }
    Write-Output ('Result: nothing was changed: another version of {0} is already installed, not {1}.' -f $Id, $Version)
    exit 1
}
Write-Output ('Result: {0} was not installed: {1}.' -f $wanted, (Get-WingetMeaning $exit))
exit 1
