<#
.SYNOPSIS
Shows the proxy settings: the system (WinHTTP) proxy, every signed-in user's, and the proxy environment variables.

.DESCRIPTION
EasyRMM built-in script win.network.proxy-settings. Read-only. A user name and password inside a proxy address are
never shown.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-24} {1}' -f ($Name + ':'), $Value)
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

# A proxy address may carry "user:password@". Neither is shown: in each piece of the text (pieces are divided by
# spaces and semicolons) whatever stands before the last @, after a leading "http=" or "http://", is taken out.
function Hide-Login {
    param([string]$Text)
    $pieces = foreach ($piece in [regex]::Split($Text, '([\s;]+)')) {
        $at = $piece.LastIndexOf('@')
        if ($at -lt 0) {
            $piece
            continue
        }
        $start = [regex]::Match($piece, '^([A-Za-z][A-Za-z0-9+.-]*=)?([A-Za-z][A-Za-z0-9+.-]*://)?').Value
        if ($start.Length -gt $at) { $start = '' }
        $start + '(login hidden)' + $piece.Substring($at)
    }
    $pieces -join ''
}

# The account behind a security identifier; the identifier itself when Windows cannot say.
function Get-AccountName {
    param([string]$Sid)
    try {
        (New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList $Sid).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

# Windows keeps the WinHTTP proxy as one binary value: a size, a counter, flags (2 = a proxy is named), then the
# proxy and the list of exceptions, each as a length and that many characters.
function Read-WinHttpProxy {
    param([byte[]]$Blob)
    $unknown = [pscustomobject]@{ Known = $false; Proxy = ''; Bypass = '' }
    if (-not $Blob -or $Blob.Length -lt 20) { return $unknown }
    $flags = [System.BitConverter]::ToInt32($Blob, 8)
    $proxyLength = [System.BitConverter]::ToInt32($Blob, 12)
    if ($proxyLength -lt 0 -or 16 + $proxyLength + 4 -gt $Blob.Length) { return $unknown }
    $proxy = [System.Text.Encoding]::ASCII.GetString($Blob, 16, $proxyLength)
    $bypassLength = [System.BitConverter]::ToInt32($Blob, 16 + $proxyLength)
    if ($bypassLength -lt 0 -or 20 + $proxyLength + $bypassLength -gt $Blob.Length) { return $unknown }
    $bypass = [System.Text.Encoding]::ASCII.GetString($Blob, 20 + $proxyLength, $bypassLength)
    if (($flags -band 2) -eq 0) { $proxy = '' }
    [pscustomobject]@{ Known = $true; Proxy = $proxy; Bypass = $bypass }
}

# One user's settings (or the machine's), read from an "Internet Settings" key and the policy key beside it.
function Get-InternetSetting {
    param([string]$Root)
    $own = Get-ItemProperty -LiteralPath ('{0}\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -f $Root) -ErrorAction SilentlyContinue
    $policy = Get-ItemProperty -LiteralPath ('{0}\Software\Policies\Microsoft\Windows\CurrentVersion\Internet Settings' -f $Root) -ErrorAction SilentlyContinue
    $byPolicy = $false
    $from = $own
    if ($policy -and ($null -ne $policy.ProxyEnable -or $policy.ProxyServer -or $policy.AutoConfigURL)) {
        $from = $policy
        $byPolicy = $true
    }
    $connection = (Get-ItemProperty -LiteralPath ('{0}\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -f $Root) -Name DefaultConnectionSettings -ErrorAction SilentlyContinue).DefaultConnectionSettings
    # In that value the ninth byte holds the switches; 8 is "detect settings automatically".
    $detect = if ($connection -and $connection.Length -gt 8) { if (($connection[8] -band 8) -ne 0) { 'yes' } else { 'no' } } else { 'never set (Windows then detects)' }
    [pscustomobject]@{
        Found    = [bool]$own -or [bool]$policy
        Enabled  = [bool]($from -and $from.ProxyEnable -eq 1)
        Server   = if ($from -and $from.ProxyServer) { Hide-Login "$($from.ProxyServer)" } else { '' }
        Override = if ($from -and $from.ProxyOverride) { "$($from.ProxyOverride)" } else { '' }
        Script   = if ($from -and $from.AutoConfigURL) { Hide-Login "$($from.AutoConfigURL)" } else { '' }
        Detect   = $detect
        ByPolicy = $byPolicy
    }
}

function Write-InternetSetting {
    param($Setting)
    if (-not $Setting.Found) {
        Write-Output 'No proxy settings were ever made here.'
        return
    }
    $proxy = if ($Setting.Enabled -and $Setting.Server) { 'on: {0}' -f $Setting.Server } elseif ($Setting.Enabled) { 'on, and no server is named' } elseif ($Setting.Server) { 'off (the server {0} is kept for later)' -f $Setting.Server } else { 'off' }
    Write-Pair 'Proxy server' $proxy
    Write-Pair 'Exceptions' $(if ($Setting.Override) { $Setting.Override } else { 'none' })
    Write-Pair 'Configuration script' $(if ($Setting.Script) { $Setting.Script } else { 'none' })
    Write-Pair 'Detect automatically' $Setting.Detect
    if ($Setting.ByPolicy) { Write-Output 'These are set by a policy.' }
}

# What is set, for the last line: whose it is, and what.
$inUse = New-Object -TypeName System.Collections.Specialized.OrderedDictionary
function Add-Use {
    param([string]$Who, [string]$What)
    if (-not $inUse.Contains($Who)) { $inUse[$Who] = @() }
    $inUse[$Who] += $What
}

# --- The system proxy ---
Write-Output '== System proxy (WinHTTP), which Windows services use =='
$netsh = Join-Path -Path $env:SystemRoot -ChildPath 'System32\netsh.exe'
Invoke-Native $netsh @('winhttp', 'show', 'proxy') | Where-Object { $_.Trim() } | ForEach-Object { Write-Output (Hide-Login $_.TrimEnd()) }
$blob = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -Name WinHttpSettings -ErrorAction SilentlyContinue).WinHttpSettings
$system = if ($blob) { Read-WinHttpProxy $blob } else { [pscustomobject]@{ Known = $true; Proxy = ''; Bypass = '' } }
if ($system.Known -and $system.Proxy) { Add-Use 'the system' ('WinHTTP proxy {0}' -f (Hide-Login $system.Proxy)) }
Write-Output ''

# --- Whose settings count ---
Write-Output '== Whose settings programs use =='
$perUser = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings' -Name ProxySettingsPerUser -ErrorAction SilentlyContinue).ProxySettingsPerUser
if ($null -ne $perUser -and $perUser -eq 0) {
    Write-Output 'Per machine: a policy makes every user use the machine''s settings, which are:'
    $machine = Get-InternetSetting 'HKLM:'
    Write-InternetSetting $machine
    if ($machine.Enabled -and $machine.Server) { Add-Use 'every user' ('proxy {0}' -f $machine.Server) }
    if ($machine.Script) { Add-Use 'every user' ('configuration script {0}' -f $machine.Script) }
} else {
    Write-Output 'Per user (the default): each user has settings of their own, listed below.'
}
Write-Output ''

# --- Each signed-in user, and the system account that services run as ---
# A signed-in user's registry is loaded below HKEY_USERS: local and domain accounts start with S-1-5-21,
# Microsoft Entra accounts with S-1-12-1. S-1-5-18 is the system account.
$hives = @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-[0-9-]+$' -or $_.PSChildName -eq 'S-1-5-18' } | Sort-Object -Property PSChildName)
$users = 0
foreach ($hive in $hives) {
    $sid = $hive.PSChildName
    $name = Get-AccountName $sid
    $isSystem = $sid -eq 'S-1-5-18'
    if (-not $isSystem) { $users++ }
    Write-Output ('== {0}{1} ==' -f $name, $(if ($isSystem) { ' (the system account)' } else { '' }))
    $root = 'Registry::HKEY_USERS\{0}' -f $sid
    $setting = Get-InternetSetting $root
    Write-InternetSetting $setting
    if ($setting.Enabled -and $setting.Server) { Add-Use $name ('proxy {0}' -f $setting.Server) }
    if ($setting.Script) { Add-Use $name ('configuration script {0}' -f $setting.Script) }
    $environment = Get-ItemProperty -LiteralPath ('{0}\Environment' -f $root) -ErrorAction SilentlyContinue
    foreach ($variable in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY') {
        if ($environment -and $environment.$variable) {
            Write-Pair ('Variable ' + $variable) (Hide-Login "$($environment.$variable)")
            if ($variable -ne 'NO_PROXY') { Add-Use $name ('variable {0}' -f $variable) }
        }
    }
    Write-Output ''
}
if ($users -eq 0) {
    Write-Output 'No user is signed in; the settings of users who are not signed in cannot be read.'
    Write-Output ''
}

# --- The machine's environment ---
Write-Output '== Proxy environment variables of the machine =='
$any = $false
foreach ($variable in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY') {
    $value = [System.Environment]::GetEnvironmentVariable($variable, 'Machine')
    if ($value) {
        $any = $true
        Write-Pair $variable (Hide-Login $value)
        if ($variable -ne 'NO_PROXY') { Add-Use 'the machine''s environment' ('variable {0}' -f $variable) }
    }
}
if (-not $any) { Write-Output 'None is set.' }
Write-Output ''

if (-not $system.Known) {
    Write-Output 'Mind: the system proxy is stored in a form this script does not know; read what Windows says in the first section.'
    Write-Output ''
}
if ($inUse.Count -eq 0) {
    $who = if ($users -eq 0) { 'no user is signed in' } elseif ($users -eq 1) { 'the signed-in user has none' } else { 'none of the {0} signed-in users has one' -f $users }
    Write-Output ('Result: no proxy is in use: the system connects directly, {0}, and no proxy variable is set.' -f $who)
} else {
    $parts = @(foreach ($who in $inUse.Keys) { '{0} ({1})' -f $who, ($inUse[$who] -join ', ') })
    Write-Output ('Result: a proxy is set for {0}.' -f ($parts -join '; '))
}
exit 0
