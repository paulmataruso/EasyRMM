<#
.SYNOPSIS
Installs Chocolatey, the package manager, by the publisher's own install script, when it is not on the computer.

.DESCRIPTION
EasyRMM built-in script win.software.chocolatey-install. Where Chocolatey is already installed the script only says
which version and changes nothing. Otherwise it changes the computer: it downloads Chocolatey's official install
script from https://community.chocolatey.org/install.ps1 over TLS 1.2 into a folder only SYSTEM and Administrators
can reach, and runs it. The installer puts Chocolatey in C:\ProgramData\chocolatey, adds its bin folder to the
machine's path and restricts who may change the folder. This is the one built-in script that runs code from the
internet, and it does so only from that one address, which is not an argument.
With -WhatIf it checks that the address answers and only says what it would do.
Exit code 0: Chocolatey is installed, now or already, or would be. Exit code 1: it was not installed.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
)

$ErrorActionPreference = 'Stop'

# The only address this script reads from. It is not an argument.
$installUrl = 'https://community.chocolatey.org/install.ps1'

# Chocolatey's installer needs TLS 1.2: Windows PowerShell 5.1 does not always offer it by itself.
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

# Where Chocolatey's installer puts it, for the whole computer.
$root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
if (-not $root) { $root = Join-Path $env:ProgramData 'chocolatey' }
$choco = Join-Path $root 'bin\choco.exe'

function Get-ChocoVersion {
    # choco prints its version number and nothing else for --version.
    $text = & $choco --version 2>&1 | Out-String
    $text.Trim()
}

if (Test-Path -LiteralPath $choco -PathType Leaf) {
    $version = Get-ChocoVersion
    Write-Output ('Chocolatey is installed in {0}.' -f $root)
    Write-Output ('Result: Chocolatey {0} is already installed; nothing was changed.' -f $version)
    exit 0
}

# The official installer refuses a folder that already holds files, so a half-installed or foreign folder is said, not touched.
if ((Test-Path -LiteralPath $root) -and @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue).Count -gt 0) {
    Write-Output ('Result: nothing was installed: {0} exists and holds files, but has no bin\choco.exe. Move or remove that folder, then run this again.' -f $root)
    exit 1
}

# Is the address reachable? A dry run says so too.
try {
    $answer = Invoke-WebRequest -Uri $installUrl -Method Head -UseBasicParsing -TimeoutSec 30
    Write-Output ('{0} answered: HTTP {1}.' -f $installUrl, [int]$answer.StatusCode)
} catch {
    Write-Output ('Result: nothing was installed: {0} could not be reached: {1}' -f $installUrl, $_.Exception.Message)
    exit 1
}

if (-not $PSCmdlet.ShouldProcess('Chocolatey', 'download its install script and run it')) {
    Write-Output ('Result: nothing was changed (dry run): the script would download {0} over TLS 1.2 and run it, which installs Chocolatey in {1}.' -f $installUrl, $root)
    exit 0
}

# A folder of its own that only SYSTEM and Administrators reach, so that no one can change the script between the
# download and the run.
$work = Join-Path $env:SystemRoot ('Temp\easyrmm-choco-' + [guid]::NewGuid().ToString('N'))
try {
    [void](New-Item -ItemType Directory -Path $work)
    & icacls.exe $work /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Output 'Result: nothing was installed: the working folder could not be made private.'
        exit 1
    }
    $script = Join-Path $work 'install.ps1'
    Invoke-WebRequest -Uri $installUrl -OutFile $script -UseBasicParsing -TimeoutSec 120
    if ((Get-Item -LiteralPath $script).Length -lt 1000) {
        Write-Output 'Result: nothing was installed: what the address sent is too short to be Chocolatey''s install script.'
        exit 1
    }
    Write-Output '== Chocolatey install script =='
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $info.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $script + '"'
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($info)
    $out = $process.StandardOutput.ReadToEndAsync()
    $err = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(600000)) {
        try { $process.Kill() } catch { $null = $_ }
        Write-Output 'Result: Chocolatey''s install script had not finished after 10 minutes and was stopped. Look at the computer; it may be half installed.'
        exit 1
    }
    $process.WaitForExit()
    $exit = $process.ExitCode
    [void]$out.Wait(10000)
    [void]$err.Wait(10000)
    foreach ($line in (($out.Result + "`n" + $err.Result) -split "`n")) {
        $text = ($line.TrimEnd("`r") -replace '[^\x20-\x7e]', '?').TrimEnd()
        if ($text -ne '') { Write-Output $text }
    }
    Write-Output ''
    if ($exit -ne 0) {
        Write-Output ('Result: Chocolatey was not installed: its install script ended with exit code {0}; what it said is above.' -f $exit)
        exit 1
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

# The installer may have chosen another folder through ChocolateyInstall: read it again.
$root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
if (-not $root) { $root = Join-Path $env:ProgramData 'chocolatey' }
$choco = Join-Path $root 'bin\choco.exe'
if (-not (Test-Path -LiteralPath $choco -PathType Leaf)) {
    Write-Output ('Result: the install script ended well, but there is no choco.exe in {0}\bin: check the computer.' -f $root)
    exit 1
}
Write-Output ('Result: Chocolatey {0} was installed in {1}. Use it from Software installs, or with choco in a new PowerShell window.' -f (Get-ChocoVersion), $root)
exit 0
