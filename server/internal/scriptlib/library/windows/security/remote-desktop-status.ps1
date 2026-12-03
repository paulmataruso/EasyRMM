<#
.SYNOPSIS
Shows whether Remote Desktop is on, how it is secured, which firewall rules let it in, who may connect and who is.

.DESCRIPTION
EasyRMM built-in script win.security.remote-desktop-status. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-30} {1}' -f ($Name + ':'), $Value)
}

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

# Reads one named value; $null when the key or the value is not there.
function Get-RegistryValue {
    param([string]$Path, [string]$Name)
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $key) { return $null }
    $key.GetValue($Name, $null)
}

$policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$serverPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$listenerPath = $serverPath + '\WinStations\RDP-Tcp'

# A setting with where it comes from: a policy, where there is one, wins over the computer's own setting.
function Get-RdpSetting {
    param([string]$Name, [string]$LocalPath)
    $value = Get-RegistryValue $policyPath $Name
    if ($null -ne $value) { return [pscustomobject]@{ Value = [int]$value; Source = 'set by policy' } }
    $value = Get-RegistryValue $LocalPath $Name
    if ($null -ne $value) { return [pscustomobject]@{ Value = [int]$value; Source = 'local setting' } }
    [pscustomobject]@{ Value = $null; Source = 'not set' }
}

$deny = Get-RdpSetting 'fDenyTSConnections' $serverPath
$nla = Get-RdpSetting 'UserAuthentication' $listenerPath
$layer = Get-RdpSetting 'SecurityLayer' $listenerPath
$level = Get-RdpSetting 'MinEncryptionLevel' $listenerPath
$portValue = Get-RegistryValue $listenerPath 'PortNumber'
$port = if ($null -ne $portValue) { [int]$portValue } else { 3389 }
$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'TermService'"

$allowed = $null -ne $deny.Value -and $deny.Value -eq 0
$serviceUsable = $null -ne $service -and $service.StartMode -ne 'Disabled'
$on = $allowed -and $serviceUsable
$listening = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue).Count -gt 0
$nlaOn = $null -ne $nla.Value -and $nla.Value -eq 1

Write-Output '== Remote Desktop =='
$stateText = if ($on) { 'ON' } elseif ($allowed) { 'off: allowed in the settings, but the service is disabled' } else { 'off' }
Write-Pair 'Remote Desktop' ('{0} ({1})' -f $stateText, $deny.Source)
Write-Pair 'Service' $(if ($null -eq $service) { 'not installed' } else { '{0} (start type: {1})' -f $service.State.ToLower(), $service.StartMode.ToLower() })
Write-Pair 'Port' ('{0}, {1}' -f $port, $(if ($listening) { 'listening' } else { 'not listening' }))
Write-Pair 'Network Level Authentication' ('{0} ({1})' -f $(if ($nlaOn) { 'required' } else { 'NOT required' }), $nla.Source)
$layerText = switch ($layer.Value) {
    0 { 'RDP''s own, which does not prove the computer''s identity' }
    1 { 'negotiated: TLS where the client can' }
    2 { 'TLS' }
    default { 'not set' }
}
Write-Pair 'Security layer' $layerText
$levelText = switch ($level.Value) {
    1 { 'low' }
    2 { 'as the client can' }
    3 { 'high' }
    4 { 'FIPS' }
    default { 'not set' }
}
Write-Pair 'Encryption level' $levelText
Write-Output ''

# --- Firewall rules: those of Windows' own Remote Desktop group (named by its resource, whatever the language),
# and any other enabled rule that lets the Remote Desktop port in. The filters are fetched in bulk and joined.
Write-Output '== Firewall rules for Remote Desktop =='
$ruleRows = @()
$firewallError = ''
try {
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -ErrorAction Stop)
    $ports = @{}
    foreach ($filter in @(Get-NetFirewallPortFilter -PolicyStore ActiveStore -ErrorAction Stop)) { $ports[[string]$filter.InstanceID] = $filter }
    $addresses = @{}
    foreach ($filter in @(Get-NetFirewallAddressFilter -PolicyStore ActiveStore -ErrorAction Stop)) { $addresses[[string]$filter.InstanceID] = $filter }
    $ruleRows = @($rules | ForEach-Object {
            $id = [string]$_.InstanceID
            $filter = $ports[$id]
            $localPorts = if ($null -ne $filter) { @($filter.LocalPort | ForEach-Object { "$_" }) } else { @() }
            $inGroup = [string]$_.Group -eq '@FirewallAPI.dll,-28752'
            $namesPort = [string]$_.Enabled -eq 'True' -and [string]$_.Action -eq 'Allow' -and $localPorts -contains "$port"
            if ($inGroup -or $namesPort) {
                $address = $addresses[$id]
                $remote = if ($null -ne $address) { (@($address.RemoteAddress | ForEach-Object { "$_" }) -join ', ') } else { 'Any' }
                if ($remote -eq 'Any' -or $remote -eq '') { $remote = 'any' }
                if ($remote.Length -gt 60) { $remote = $remote.Substring(0, 57) + '...' }
                [pscustomobject]@{
                    Rule               = if ($_.DisplayName) { [string]$_.DisplayName } else { [string]$_.Name }
                    Enabled            = if ([string]$_.Enabled -eq 'True') { 'yes' } else { 'no' }
                    Action             = ([string]$_.Action).ToLower()
                    Profiles           = ([string]$_.Profile).Replace('Any', 'all')
                    Protocol           = if ($null -ne $filter) { [string]$filter.Protocol } else { 'any' }
                    Port               = if ($localPorts.Count -gt 0) { $localPorts -join ', ' } else { 'any' }
                    'Remote addresses' = $remote
                }
            }
        } | Sort-Object -Property @{ Expression = 'Enabled'; Descending = $true }, Rule)
} catch {
    $firewallError = $_.Exception.Message.Trim()
}
$lettingIn = @($ruleRows | Where-Object { $_.Enabled -eq 'yes' -and $_.Action -eq 'allow' })
if ($firewallError) {
    Write-Output ('Windows Firewall does not answer: {0}' -f $firewallError)
} elseif ($ruleRows.Count -eq 0) {
    Write-Output 'none'
} else {
    Write-Table @($ruleRows | Select-Object -First 40)
    if ($ruleRows.Count -gt 40) { Write-Output ('... and {0} more.' -f ($ruleRows.Count - 40)) }
}
Write-Output ''

# --- Who may connect: the administrators, and the members of the group Remote Desktop Users, which is found by its
# identifier because its name follows the language of Windows.
Write-Output '== Who may connect =='
$members = @()
$groupName = 'Remote Desktop Users'
try {
    $sid = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-555'
    $groupName = $sid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
    $group = [ADSI]('WinNT://./{0},group' -f $groupName)
    $members = @($group.psbase.Invoke('Members') | ForEach-Object {
            $path = [string]$_.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $_, $null)
            ($path -replace '^WinNT://', '' -split '/' | Select-Object -Last 2) -join '\'
        } | Sort-Object)
    Write-Output 'The members of the Administrators group, unless a policy takes that right away, and the members of'
    Write-Output ('the group "{0}" ({1}):' -f $groupName, $members.Count)
    if ($members.Count -eq 0) {
        Write-Output '  none'
    } else {
        $members | Select-Object -First 50 | ForEach-Object { Write-Output ('  ' + $_) }
        if ($members.Count -gt 50) { Write-Output ('  ... and {0} more.' -f ($members.Count - 50)) }
    }
} catch {
    Write-Output ('The group Remote Desktop Users could not be read: {0}' -f $_.Exception.Message.Trim())
}
Write-Output ''

# --- Sessions now, from quser. Its words follow the language of Windows, so only its shape is read: a session
# over Remote Desktop is named rdp-tcp#..., the one at the screen console, and a disconnected one has no name.
Write-Output '== Sessions now =='
$sessions = @()
$quser = Join-Path $env:SystemRoot 'System32\quser.exe'
if (-not (Test-Path -LiteralPath $quser)) {
    Write-Output 'This edition of Windows has no tool to list sessions (and no Remote Desktop server).'
} else {
    # A line is: a mark, the user (padded with spaces), the session's name or nothing, its number and its state.
    # The first pattern takes the user up to the padding, so that a name with a space in it stays whole; the second
    # is for a name so long that no padding is left.
    $padded = '^[\s>](?<user>\S.{0,21}?)\s{2,}(?:(?<session>\S+)\s+)?(?<id>\d+)\s+\S+'
    $tight = '^[\s>](?<user>\S+)\s+(?:(?<session>\S+)\s+)?(?<id>\d+)\s+\S+'
    $sessions = @(Invoke-Native $quser @() | ForEach-Object {
            if ($_ -match $padded -or $_ -match $tight) {
                $name = [string]$Matches['session']
                [pscustomobject]@{
                    User    = $Matches['user']
                    Id      = [int]$Matches['id']
                    Session = if ($name -like 'rdp-*') { 'Remote Desktop, connected' } elseif ($name -eq 'console') { 'at the computer' } elseif ($name) { 'connected ({0})' -f $name } else { 'disconnected' }
                }
            }
        })
    if ($sessions.Count -eq 0) {
        Write-Output 'Nobody is signed in.'
    } else {
        Write-Table $sessions
    }
}
Write-Output ''

$remoteNow = @($sessions | Where-Object { $_.Session -like 'Remote Desktop*' }).Count
if (-not $on) {
    Write-Output ('Result: Remote Desktop is {0}.' -f $stateText)
    exit 0
}
$security = if ($nlaOn) { 'Network Level Authentication is required' } else { 'Network Level Authentication is NOT required' }
$firewall = if ($firewallError) { 'the firewall rules could not be read' } elseif ($lettingIn.Count -eq 1) { '1 enabled firewall rule lets it in' } else { '{0} enabled firewall rules let it in' -f $lettingIn.Count }
$sessionText = if ($remoteNow -eq 1) { '1 Remote Desktop session is connected now' } else { '{0} Remote Desktop sessions are connected now' -f $remoteNow }
Write-Output ('Result: Remote Desktop is on at port {0}; {1}; {2}; "{3}" has {4} members; {5}.' -f $port, $security, $firewall, $groupName, $members.Count, $sessionText)
exit 0
