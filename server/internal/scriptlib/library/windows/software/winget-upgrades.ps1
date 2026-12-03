<#
.SYNOPSIS
Lists the programs that winget could upgrade to a newer version. Nothing is installed.

.DESCRIPTION
EasyRMM built-in script win.software.winget-upgrades. Read-only.
winget is asked as the SYSTEM account, which sees the programs installed for the whole machine.
Exit code 0: the list was made, or winget is not on this computer. Exit code 1: winget could not make the list.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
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

function Get-WingetMeaning {
    param([int]$Code)
    $hex = '0x{0:X8}' -f $Code
    $known = @{
        '0x8A150008' = 'the installer could not be downloaded'
        '0x8A150014' = 'no package was found'
        '0x8A150019' = 'winget wants administrator rights'
        '0x8A15003A' = 'Group Policy blocks winget'
        '0x8A150045' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A150046' = 'the source agreements were not accepted'
        '0x8A15004B' = 'the winget source could not be opened; is the internet reachable?'
        '0x8A15006D' = 'a service winget needs is busy or unavailable; try again later'
        '0xC0000135' = 'a library that winget needs was not found (the Visual C++ runtime)'
    }
    if ($known.ContainsKey($hex)) { return '{0} (winget exit code {1})' -f $known[$hex], $hex }
    'winget exit code {0}' -f $hex
}

$script:Winget = Find-Winget
if ($null -eq $script:Winget) {
    Write-Output 'Result: does not apply: winget (App Installer) is not installed on this computer.'
    exit 0
}
Add-WingetRuntimePath

$versionLines = @(Invoke-Winget @('--version'))
if ($script:NativeExit -ne 0) {
    Write-Output ('Program: {0}' -f $script:Winget)
    $versionLines | ForEach-Object { Write-Output $_ }
    Write-Output ('Result: winget is installed but does not start as the SYSTEM account: {0}.' -f (Get-WingetMeaning $script:NativeExit))
    exit 1
}
Write-Output '== winget =='
Write-Output ('Version: {0}' -f ($versionLines -join ' '))
Write-Output ('Program: {0}' -f $script:Winget)
Write-Output ''

$lines = @(Invoke-Winget @('upgrade', '--source', 'winget', '--accept-source-agreements', '--disable-interactivity') -Seconds 400)
$exit = $script:NativeExit

# winget prints a header, a line of dashes and a row for each package, in columns padded with spaces. The words are in
# the computer's language, so the table is read by its shape.
$rule = -1
for ($i = 1; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^-{10,}$') { $rule = $i; break }
}
$rows = @()
$after = @()
$readable = $true
if ($rule -ge 1) {
    $starts = @([regex]::Matches($lines[$rule - 1], '\S+') | ForEach-Object { $_.Index })
    if ($starts.Count -ne 4) {
        $readable = $false
    } else {
        $next = $rule + 1
        while ($next -lt $lines.Count) {
            $line = $lines[$next]
            $aligned = $line.Length -gt $starts[3]
            foreach ($start in $starts[1..3]) {
                $aligned = $aligned -and $line[$start - 1] -eq ' ' -and $line[$start] -ne ' '
            }
            if (-not $aligned) { break }
            $rows += [pscustomobject]@{
                Name      = $line.Substring(0, $starts[1]).Trim()
                Id        = $line.Substring($starts[1], $starts[2] - $starts[1]).Trim()
                Installed = $line.Substring($starts[2], $starts[3] - $starts[2]).Trim()
                Available = $line.Substring($starts[3]).Trim()
            }
            $next++
        }
        if ($next -lt $lines.Count) { $after = @($lines[$next..($lines.Count - 1)]) }
        # The line that counts the rows says nothing new.
        if ($after.Count -gt 0 -and $after[0] -match ('^\s*{0}\b' -f $rows.Count)) { $after = @($after | Select-Object -Skip 1) }
    }
} else {
    $after = $lines
}

# Without a table, these exit codes still mean that winget worked. 0x8A150014: no package was found. 0x8A15002B: no
# update applies.
$nothing = $exit -eq 0 -or $exit -eq 0x8A150014 -or $exit -eq 0x8A15002B

Write-Output '== Newer versions that winget offers =='
if (-not $readable) {
    $lines | ForEach-Object { Write-Output $_ }
    Write-Output ''
    Write-Output 'Result: winget answered with a table this script cannot read; its answer is above.'
    exit 0
}
if ($rows.Count -gt 0) {
    Write-Table ($rows | Sort-Object -Property Name, Id)
} elseif ($nothing) {
    Write-Output 'None.'
}
if ($after.Count -gt 0) {
    Write-Output ''
    Write-Output 'winget says:'
    $after | ForEach-Object { Write-Output ('  ' + $_) }
}
Write-Output ''
Write-Output 'As the SYSTEM account, winget does not see what a user installed only for themselves.'

if ($rows.Count -gt 0) {
    Write-Output ('Result: programs that winget has a newer version of: {0}.' -f $rows.Count)
    exit 0
}
if ($nothing) {
    Write-Output 'Result: winget has no newer version to offer for the programs of this computer.'
    exit 0
}
Write-Output ('Result: winget could not list the upgrades: {0}.' -f (Get-WingetMeaning $exit))
exit 1
