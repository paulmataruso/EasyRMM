<#
.SYNOPSIS
Lists the runtimes on this computer: .NET Framework, .NET, Visual C++ redistributables, Java, PowerShell 7 and Python.

.DESCRIPTION
EasyRMM built-in script win.software.runtimes. Read-only.
It reads the registry and the folders the runtimes install to; it starts none of them.
Exit code 0 always, unless the registry cannot be read at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Invoke-Bounded {
    # Runs a script block on a second thread and waits for it no longer than the limit. The Store commands go through
    # Windows' servicing stack, which can stop answering; then the script ends with a Result line instead of waiting
    # for its whole timeout. A change (-Change) that is still running is left to run, and the script says so.
    param([scriptblock]$Script, [object[]]$Arguments = @(), [int]$Seconds = 120, [string]$What, [switch]$Change)
    $shell = [powershell]::Create()
    [void]$shell.AddScript($Script)
    foreach ($argument in $Arguments) { [void]$shell.AddArgument($argument) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        if ($Change) {
            Write-Output ('Result: Windows had not finished {0} after {1} minutes and was left to go on. Look at the computer; the outcome is not known.' -f $What, [math]::Round($Seconds / 60))
        } else {
            Write-Output ('Result: Windows did not answer in {0} seconds when asked for {1}. Nothing was changed; its app service may be stuck.' -f $Seconds, $What)
        }
        exit 1
    }
    try {
        $result = $shell.EndInvoke($pending)
        # A change that reported an error without stopping did not work.
        if ($Change -and $shell.Streams.Error.Count -gt 0) { throw $shell.Streams.Error[0].Exception }
        $result
    } catch {
        if ($null -ne $_.Exception.InnerException) { throw $_.Exception.InnerException } else { throw }
    } finally {
        $shell.Dispose()
    }
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Section {
    param([string]$Title, $Rows)
    Write-Output ('== {0} ==' -f $Title)
    if (@($Rows).Count -eq 0) { Write-Output 'None found.' } else { Write-Table $Rows }
    Write-Output ''
}

function New-Row {
    param([string]$Runtime, [string]$Version, [string]$Bits, [string]$Where)
    [pscustomobject]@{
        Runtime = $Runtime
        Version = if ($Version -ne '') { $Version } else { '-' }
        Bits    = $Bits
        Where   = if ($Where -ne '') { $Where.TrimEnd('\') } else { '-' }
    }
}

function Get-Text {
    param($Key, [string]$ValueName)
    $value = $Key.GetValue($ValueName, $null)
    if ($null -eq $value) { return '' }
    (("$value") -replace '[\x00-\x1f]', ' ').Trim()
}

function Open-Key {
    # A key of the machine's registry on its 64-bit or 32-bit side, or of the loaded users' registries; $null when it is not there.
    param([string]$Hive, [string]$View, [string]$Path)
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive, [Microsoft.Win32.RegistryView]$View)
    try {
        try { return $root.OpenSubKey($Path) } catch { return $null }
    } finally {
        $root.Close()
    }
}

function Get-SortableVersion {
    param([string]$Text)
    $number = [version]'0.0'
    if ($Text -match '^\d+(\.\d+){1,3}' -and [version]::TryParse($Matches[0], [ref]$number)) { return $number }
    [version]'0.0'
}

function Get-AccountName {
    param([string]$Sid)
    try {
        (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

# The two sides of the machine's registry, and the two Program Files folders.
$is64 = [Environment]::Is64BitOperatingSystem
$views = if ($is64) { @(@{ View = 'Registry64'; Bits = '64-bit' }, @{ View = 'Registry32'; Bits = '32-bit' }) } else { @(@{ View = 'Default'; Bits = '32-bit' }) }
$programFiles = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$folders = @(@{ Path = $programFiles; Bits = $(if ($is64) { '64-bit' } else { '32-bit' }) })
if ($is64 -and ${env:ProgramFiles(x86)}) { $folders += @{ Path = ${env:ProgramFiles(x86)}; Bits = '32-bit' } }
$nativeView = $views[0].View
$nativeBits = $views[0].Bits

# The installed programs, as the Uninstall keys of the machine list them: where Visual C++ and Java are found.
$installed = @()
foreach ($view in $views) {
    $uninstall = Open-Key 'LocalMachine' $view.View 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    if ($null -eq $uninstall) { continue }
    try {
        foreach ($id in $uninstall.GetSubKeyNames()) {
            $key = $null
            try { $key = $uninstall.OpenSubKey($id) } catch { $key = $null }
            if ($null -eq $key) { continue }
            try {
                $display = Get-Text $key 'DisplayName'
                if ($display -eq '') { continue }
                $installed += [pscustomobject]@{
                    Name     = $display
                    Version  = Get-Text $key 'DisplayVersion'
                    Location = Get-Text $key 'InstallLocation'
                    Bits     = $view.Bits
                    System   = (Get-Text $key 'SystemComponent') -eq '1'
                }
            } finally {
                $key.Close()
            }
        }
    } finally {
        $uninstall.Close()
    }
}

# Store apps of any user: where PowerShell 7 and Python can also come from.
$storeApps = @()
if (Get-Command -Name Get-AppxPackage -ErrorAction SilentlyContinue) {
    try {
        $storeApps = @(Invoke-Bounded -Script { $ErrorActionPreference = 'Stop'; Get-AppxPackage -AllUsers } -What 'the list of Store apps' | Where-Object { $_.Name -match '^(Microsoft\.PowerShell(Preview)?|PythonSoftwareFoundation\.Python\..+)$' })
    } catch {
        Write-Verbose ('The Store apps could not be listed: {0}' -f $_.Exception.Message)
    }
}

# --- .NET Framework: the release number says which 4.x it is.
$framework = @()
$frameworkName = ''
$full = Open-Key 'LocalMachine' $nativeView 'SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full'
if ($null -ne $full) {
    $release = 0
    [void][int]::TryParse((Get-Text $full 'Release'), [ref]$release)
    $names = @(
        @(533320, '4.8.1'), @(528040, '4.8'), @(461808, '4.7.2'), @(461308, '4.7.1'), @(460798, '4.7'), @(394802, '4.6.2'),
        @(394254, '4.6.1'), @(393295, '4.6'), @(379893, '4.5.2'), @(378675, '4.5.1'), @(378389, '4.5')
    )
    $frameworkName = '4 (before 4.5)'
    foreach ($name in $names) {
        if ($release -ge $name[0]) { $frameworkName = $name[1]; break }
    }
    $framework += New-Row ('.NET Framework {0}' -f $frameworkName) ('{0} (release {1})' -f (Get-Text $full 'Version'), $release) $nativeBits (Get-Text $full 'InstallPath')
    $full.Close()
}
$old = Open-Key 'LocalMachine' $nativeView 'SOFTWARE\Microsoft\NET Framework Setup\NDP\v3.5'
if ($null -ne $old) {
    if ((Get-Text $old 'Install') -eq '1') {
        $servicePack = Get-Text $old 'SP'
        $label = if ($servicePack -ne '' -and $servicePack -ne '0') { '.NET Framework 3.5 SP{0}' -f $servicePack } else { '.NET Framework 3.5' }
        $framework += New-Row $label (Get-Text $old 'Version') $nativeBits (Get-Text $old 'InstallPath')
    }
    $old.Close()
}
Write-Section '.NET Framework' $framework

# --- .NET (formerly .NET Core): each runtime and SDK is a folder named by its version.
$dotnetNames = @{
    'Microsoft.NETCore.App'        = '.NET Runtime'
    'Microsoft.AspNetCore.App'     = 'ASP.NET Core Runtime'
    'Microsoft.WindowsDesktop.App' = '.NET Desktop Runtime'
}
$dotnet = @()
foreach ($folder in $folders) {
    $root = Join-Path $folder.Path 'dotnet'
    foreach ($kind in @($dotnetNames.Keys | Sort-Object)) {
        $shared = Join-Path (Join-Path $root 'shared') $kind
        foreach ($version in @(Get-ChildItem -LiteralPath $shared -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+\.\d+\.\d+' })) {
            $dotnet += New-Row $dotnetNames[$kind] $version.Name $folder.Bits $version.FullName
        }
    }
    foreach ($version in @(Get-ChildItem -LiteralPath (Join-Path $root 'sdk') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d+\.\d+\.\d+' })) {
        $dotnet += New-Row '.NET SDK' $version.Name $folder.Bits $version.FullName
    }
}
$dotnet = @($dotnet | Sort-Object -Property Runtime, @{ Expression = { Get-SortableVersion $_.Version } }, Version, Bits)
Write-Section '.NET runtimes and SDKs' $dotnet

# --- Visual C++ redistributables, as their installers registered them.
$visualC = @($installed | Where-Object { $_.Name -match '^Microsoft Visual C\+\+ \d{4}' -and $_.Name -match 'Redistributable' } | ForEach-Object {
        $bits = if ($_.Name -match '(?i)\barm64\b') { 'ARM64' } elseif ($_.Name -match '(?i)\b(x64|amd64)\b') { '64-bit' } elseif ($_.Name -match '(?i)\bx86\b') { '32-bit' } else { $_.Bits }
        $system = if ($bits -eq '32-bit' -and $is64) { 'SysWOW64' } else { 'System32' }
        # Up to 2008 the libraries are side by side in WinSxS; from 2010 on they are in the system folder.
        $year = [int]($_.Name -replace '^Microsoft Visual C\+\+ (\d{4}).*$', '$1')
        $where = if ($year -lt 2010) { Join-Path $env:SystemRoot 'WinSxS' } else { Join-Path $env:SystemRoot $system }
        New-Row ($_.Name -replace '\s+', ' ') $_.Version $bits $where
    } | Sort-Object -Property Runtime, Version, Bits -Unique)
# The 2015 and later runtime can also arrive inside another product, without a redistributable of its own in the list.
foreach ($architecture in @(@{ Name = 'x64'; Bits = '64-bit' }, @{ Name = 'x86'; Bits = '32-bit' }, @{ Name = 'arm64'; Bits = 'ARM64' })) {
    if (@($visualC | Where-Object { $_.Bits -eq $architecture.Bits -and $_.Runtime -match '^Microsoft Visual C\+\+ 20(1[5-9]|[2-9]\d)' }).Count -gt 0) { continue }
    foreach ($view in $views) {
        $runtime = Open-Key 'LocalMachine' $view.View ('SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\' + $architecture.Name)
        if ($null -eq $runtime) { continue }
        try {
            if ((Get-Text $runtime 'Installed') -ne '1') { continue }
            $system = if ($architecture.Bits -eq '32-bit' -and $is64) { 'SysWOW64' } else { 'System32' }
            $visualC += New-Row ('Microsoft Visual C++ 2015 or later runtime ({0}), without a redistributable entry' -f $architecture.Name) ((Get-Text $runtime 'Version') -replace '^v', '') $architecture.Bits (Join-Path $env:SystemRoot $system)
        } finally {
            $runtime.Close()
        }
        break
    }
}
Write-Section 'Visual C++ redistributables' $visualC

# --- Java, of any vendor, as its installer registered it.
$javaPattern = '(?i)\bJava(\s?\(TM\))?\s(SE\b|\d)|\b(OpenJDK|AdoptOpenJDK|Temurin|Corretto|Zulu|Liberica|Semeru|SapMachine)\b'
$java = @($installed | Where-Object { -not $_.System -and $_.Name -match $javaPattern } | ForEach-Object {
        New-Row ($_.Name -replace '\s+', ' ') $_.Version $_.Bits $_.Location
    } | Sort-Object -Property Runtime, Version, Bits -Unique)
Write-Section 'Java' $java
$javaHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')
if ($javaHome) {
    Write-Output ('JAVA_HOME of the machine: {0}' -f $javaHome)
    Write-Output ''
}

# --- PowerShell 7 (Windows PowerShell 5.1 is part of Windows).
$powershell = @()
foreach ($folder in $folders) {
    foreach ($program in @(Get-ChildItem -Path (Join-Path $folder.Path 'PowerShell\*\pwsh.exe') -ErrorAction SilentlyContinue)) {
        $version = "$($program.VersionInfo.ProductVersion)" -replace '\s.*$', '' -replace '\+.*$', ''
        $powershell += New-Row 'PowerShell' $version $folder.Bits $program.DirectoryName
    }
}
foreach ($app in @($storeApps | Where-Object { $_.Name -like 'Microsoft.PowerShell*' })) {
    $powershell += New-Row ('PowerShell (Store app {0})' -f $app.Name) "$($app.Version)" "$($app.Architecture)".ToLowerInvariant() "$($app.InstallLocation)"
}
Write-Section 'PowerShell 7' $powershell
Write-Output ('Windows PowerShell, which runs this script, is version {0}.' -f $PSVersionTable.PSVersion)
Write-Output ''

# --- Python: each installation registers itself, for the machine or for the user who installed it.
$python = @()
$places = @()
foreach ($view in $views) { $places += @{ Hive = 'LocalMachine'; View = $view.View; Path = 'SOFTWARE\Python'; Bits = $view.Bits; For = '' } }
$users = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Default)
foreach ($sid in @($users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-\d+(-\d+)+$' })) {
    $places += @{ Hive = 'Users'; View = 'Default'; Path = $sid + '\SOFTWARE\Python'; Bits = '-'; For = Get-AccountName $sid }
}
$users.Close()
foreach ($place in $places) {
    $root = Open-Key $place.Hive $place.View $place.Path
    if ($null -eq $root) { continue }
    try {
        foreach ($company in $root.GetSubKeyNames()) {
            # PyLauncher is the "py" starter, not a Python.
            if ($company -eq 'PyLauncher') { continue }
            $companyKey = $root.OpenSubKey($company)
            if ($null -eq $companyKey) { continue }
            try {
                foreach ($tag in $companyKey.GetSubKeyNames()) {
                    $tagKey = $companyKey.OpenSubKey($tag)
                    if ($null -eq $tagKey) { continue }
                    try {
                        $installPath = $tagKey.OpenSubKey('InstallPath')
                        if ($null -eq $installPath) { continue }
                        $where = Get-Text $installPath ''
                        $installPath.Close()
                        $version = Get-Text $tagKey 'Version'
                        if ($version -eq '') { $version = Get-Text $tagKey 'SysVersion' }
                        if ($version -eq '') { $version = $tag }
                        $bits = $place.Bits
                        $architecture = Get-Text $tagKey 'SysArchitecture'
                        if ($architecture -match '^(\d+)bit$') { $bits = $Matches[1] + '-bit' }
                        $name = Get-Text $tagKey 'DisplayName'
                        if ($name -eq '') { $name = 'Python ({0} {1})' -f $company, $tag }
                        if ($place.For -ne '') { $where = '{0} (for the user {1})' -f $where.TrimEnd('\'), $place.For }
                        $python += New-Row $name $version $bits $where
                    } finally {
                        $tagKey.Close()
                    }
                }
            } finally {
                $companyKey.Close()
            }
        }
    } finally {
        $root.Close()
    }
}
foreach ($app in @($storeApps | Where-Object { $_.Name -like 'PythonSoftwareFoundation.Python.*' })) {
    $python += New-Row ('Python (Store app {0})' -f $app.Name) "$($app.Version)" "$($app.Architecture)".ToLowerInvariant() "$($app.InstallLocation)"
}
$python = @($python | Sort-Object -Property Runtime, Version, Bits, Where -Unique)
Write-Section 'Python' $python

$frameworkText = if ($frameworkName -ne '') { '.NET Framework {0}' -f $frameworkName } else { 'no .NET Framework 4' }
$sdks = @($dotnet | Where-Object { $_.Runtime -eq '.NET SDK' }).Count
Write-Output ('Result: {0}; .NET runtimes: {1}; .NET SDKs: {2}; Visual C++ redistributables: {3}; Java: {4}; PowerShell 7: {5}; Python: {6}.' -f
    $frameworkText, ($dotnet.Count - $sdks), $sdks, $visualC.Count, $java.Count, $powershell.Count, $python.Count)
exit 0
