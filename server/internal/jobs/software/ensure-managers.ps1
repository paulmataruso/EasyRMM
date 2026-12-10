# EasyRMM "ensure package managers" (ADR-0107), run by the EasyRMM agent as
# LocalSystem on a Windows computer: it makes sure winget and Chocolatey are
# installed and working, installs what is missing when the computer is online,
# verifies both, and leaves a short report in %ProgramData%\EasyRMM
# (package-managers.json) that the agent shows on the device page. It can be
# run again at any time: what is there and works is left alone. A failure here
# never touches the agent. No argument. (Prepended: Test-AdminOnly,
# adminonly.ps1.)
# Exit codes: 0 both work, 1 one of them does not; the report says why.
#
# The functions come first, so that a test can run them against stand-ins;
# what runs the step follows the marker line below.
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

# ConvertTo-OneLine makes text from a program or an error one short printable line.
function ConvertTo-OneLine([string]$Text, [int]$Max = 200) {
    $t = (([string]$Text) -replace '[^\x20-\x7e]', ' ' -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max).Trim() }
    return $t
}

# Get-FailureReason turns an exception message into a sentence for people.
function Get-FailureReason([string]$Message, [string]$What) {
    $m = [string]$Message
    if ($m -match 'remote name could not be resolved|unable to connect|could not be reached|timed out|timeout|No such host|connection.*(refused|closed|reset)|proxy|network') {
        return (ConvertTo-OneLine ("Could not download ${What}: no internet access from this computer."))
    }
    if ($m -match 'TLS|SSL|secure channel|certificate') {
        return (ConvertTo-OneLine ("Could not download ${What}: the secure connection failed (TLS or certificate)."))
    }
    return (ConvertTo-OneLine ("Could not install ${What}: " + $m))
}

# Invoke-Program runs a program with a time limit and returns its exit code and
# output; a program that does not end in time is stopped (code -1, TimedOut).
function Invoke-Program([string]$Path, [string[]]$Arguments, [int]$Seconds = 60) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Path
    $info.Arguments = ($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($info)
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Seconds * 1000)) {
        try { $p.Kill() } catch { $null = $_ }
        return [pscustomobject]@{ Code = -1; Output = ''; TimedOut = $true }
    }
    $p.WaitForExit()
    [void]$out.Wait(5000)
    [void]$err.Wait(5000)
    return [pscustomobject]@{ Code = $p.ExitCode; Output = ($out.Result + "`n" + $err.Result); TimedOut = $false }
}

# Find-Winget returns the path of the newest winget.exe in the App Installer
# package's folder, else one on the system's path that only administrators can
# change; $null when there is none, or when the only one is not safe to run as
# LocalSystem (Unsafe is set).
function Find-Winget {
    $script:WingetUnsafe = $false
    $apps = Join-Path $env:ProgramFiles 'WindowsApps'
    $found = foreach ($dir in Get-ChildItem -Path $apps -Directory -Filter 'Microsoft.DesktopAppInstaller_*__8wekyb3d8bbwe' -ErrorAction SilentlyContinue) {
        $exe = Join-Path $dir.FullName 'winget.exe'
        $v = $null
        if ((Test-Path -LiteralPath $exe) -and [version]::TryParse(($dir.Name -split '_')[1], [ref]$v)) {
            [pscustomobject]@{ Path = $exe; Version = $v }
        }
    }
    $best = $found | Sort-Object Version -Descending | Select-Object -First 1 -ExpandProperty Path
    if ($best) { return $best }
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) {
        if (Test-AdminOnly $cmd.Source (Split-Path -Parent $cmd.Source)) { return $cmd.Source }
        $script:WingetUnsafe = $true
    }
    return $null
}

# Test-Winget runs winget and says whether it works: it answers its version
# and lists its sources, with the winget source among them.
function Test-Winget {
    $r = [ordered]@{ ok = $false; version = ''; reason = '' }
    $exe = Find-Winget
    if (-not $exe) {
        $r.reason = if ($script:WingetUnsafe) { 'winget was found where users other than administrators can change it, so EasyRMM does not run it.' } else { 'Not installed.' }
        return $r
    }
    $v = Invoke-Program $exe @('--version') 60
    if ($v.TimedOut -or $v.Code -ne 0) {
        $r.reason = ConvertTo-OneLine ('winget is installed but did not start: ' + $v.Output)
        if ($v.TimedOut) { $r.reason = 'winget is installed but did not answer in time.' }
        return $r
    }
    $r.version = (ConvertTo-OneLine $v.Output 64) -replace '^v', ''
    $s = Invoke-Program $exe @('source', 'list', '--disable-interactivity') 90
    if ($s.TimedOut -or $s.Code -ne 0 -or $s.Output -notmatch '(?m)^winget\s') {
        $r.reason = 'winget starts but cannot list its sources: ' + (ConvertTo-OneLine $s.Output 120)
        return $r
    }
    $r.ok = $true
    return $r
}

# Get-ChocoRoot is where Chocolatey's installer puts it, for the whole computer.
function Get-ChocoRoot {
    $root = [Environment]::GetEnvironmentVariable('ChocolateyInstall', 'Machine')
    if (-not $root) { $root = Join-Path $env:ProgramData 'chocolatey' }
    return $root
}

# Test-Choco runs Chocolatey and says whether it works: it answers its version.
# Any user may create a chocolatey folder under ProgramData, so it runs only
# where no one but administrators could have put or changed it.
function Test-Choco {
    $r = [ordered]@{ ok = $false; version = ''; reason = '' }
    $root = Get-ChocoRoot
    $exe = Join-Path $root 'bin\choco.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
        $r.reason = 'Not installed.'
        return $r
    }
    foreach ($f in @($exe, (Join-Path $root 'choco.exe'))) {
        if ((Test-Path -LiteralPath $f) -and -not (Test-AdminOnly $f $root)) {
            $r.reason = "Chocolatey in $root can be changed by accounts other than administrators, so EasyRMM does not run it."
            return $r
        }
    }
    $v = Invoke-Program $exe @('--version') 90
    if ($v.TimedOut -or $v.Code -ne 0) {
        $r.reason = ConvertTo-OneLine ('Chocolatey is installed but did not start: ' + $v.Output)
        if ($v.TimedOut) { $r.reason = 'Chocolatey is installed but did not answer in time.' }
        return $r
    }
    $r.version = ConvertTo-OneLine ($v.Output.Trim().Split("`n")[0]) 64
    $r.ok = $true
    return $r
}

# Install-Choco installs Chocolatey with the publisher's own install script,
# downloaded over TLS 1.2 into a folder only SYSTEM and Administrators reach.
# It returns $null when it ran, else the reason it could not.
function Install-Choco {
    $installUrl = 'https://community.chocolatey.org/install.ps1'
    $root = Get-ChocoRoot
    # The official installer refuses a folder that already holds files.
    if ((Test-Path -LiteralPath $root) -and @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue).Count -gt 0) {
        return "$root exists and holds files, but has no working Chocolatey. Move or remove that folder."
    }
    $work = Join-Path $env:SystemRoot ('Temp\easyrmm-choco-' + [guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Path $work)
        & icacls.exe $work /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { return 'The working folder could not be made private.' }
        $file = Join-Path $work 'install.ps1'
        try {
            Invoke-WebRequest -Uri $installUrl -OutFile $file -UseBasicParsing -TimeoutSec 120
        } catch {
            return (Get-FailureReason $_.Exception.Message 'Chocolatey')
        }
        if ((Get-Item -LiteralPath $file).Length -lt 1000) { return 'What the download sent is too short to be Chocolatey''s install script.' }
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $run = Invoke-Program $ps @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $file) 600
        if ($run.TimedOut) { return 'Chocolatey''s install script had not finished after 10 minutes and was stopped.' }
        if ($run.Code -ne 0) {
            if ($run.Output -match '\.NET') { return 'Chocolatey needs .NET Framework 4.8: restart the computer, and it is tried again.' }
            return ConvertTo-OneLine ('Chocolatey''s install script ended with code ' + $run.Code + ': ' + $run.Output) 200
        }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $null
}

# Install-Winget installs winget for every user, the way Microsoft documents
# for a computer where no one has signed in and for Windows Server 2019 and
# 2022: the Microsoft.WinGet.Client module's Repair-WinGetPackageManager
# -AllUsers puts App Installer and what it needs on the whole computer. It
# returns $null when it ran, else the reason it could not.
function Install-Winget {
    try {
        if (-not (Get-Module -ListAvailable -Name Microsoft.WinGet.Client)) {
            if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue | Where-Object { $_.Version -ge [version]'2.8.5.201' })) {
                [void](Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope AllUsers -ErrorAction Stop)
            }
            Install-Module -Name Microsoft.WinGet.Client -Force -Scope AllUsers -Repository PSGallery -ErrorAction Stop
        }
        Import-Module Microsoft.WinGet.Client -ErrorAction Stop
        Repair-WinGetPackageManager -AllUsers -ErrorAction Stop
    } catch {
        return (Get-FailureReason $_.Exception.Message 'winget')
    }
    return $null
}

# Save-Report writes the report the agent reads, in one step, so that it never
# reads half of it. Only these fields, and only short text.
function Save-Report($Winget, $Choco) {
    $dir = Join-Path $env:ProgramData 'EasyRMM'
    if (-not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir)
        & icacls.exe $dir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    }
    $doc = [ordered]@{
        checkedAt = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        winget    = [ordered]@{ ok = [bool]$Winget.ok; version = [string]$Winget.version; reason = [string]$Winget.reason }
        choco     = [ordered]@{ ok = [bool]$Choco.ok; version = [string]$Choco.version; reason = [string]$Choco.reason }
    }
    $tmp = Join-Path $dir 'package-managers.json.tmp'
    [IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination (Join-Path $dir 'package-managers.json') -Force
}

# ---- the step ----
$winget = Test-Winget
$choco = Test-Choco

if (-not $choco.ok -and $choco.reason -eq 'Not installed.') {
    Write-Output 'Chocolatey is not installed: installing it.'
    $why = Install-Choco
    $choco = Test-Choco
    if (-not $choco.ok -and $why) { $choco.reason = ConvertTo-OneLine $why }
}
if (-not $winget.ok -and $winget.reason -eq 'Not installed.') {
    Write-Output 'winget is not installed: installing it.'
    $why = Install-Winget
    $winget = Test-Winget
    if (-not $winget.ok -and $why) { $winget.reason = ConvertTo-OneLine $why }
}

Save-Report $winget $choco
foreach ($m in @(@('winget', $winget), @('Chocolatey', $choco))) {
    $s = $m[1]
    if ($s.ok) { Write-Output ('Result: {0} {1} works.' -f $m[0], $s.version) } else { Write-Output ('Result: {0} does not work: {1}' -f $m[0], $s.reason) }
}
if ($winget.ok -and $choco.ok) { exit 0 }
exit 1
