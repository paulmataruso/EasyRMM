<#
.SYNOPSIS
Checks the computer's basic security settings on one screen and fails when one of them is a finding.

.DESCRIPTION
EasyRMM built-in script win.security.posture-check. Read-only.
Exit code 0: no finding. Exit code 1: at least one finding; the Result line names them.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Definitions older than this, and a last Windows update longer ago than this, are findings.
$maxDefinitionAgeDays = 7
$maxUpdateAgeDays = 45

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function New-Row {
    param([string]$Item, [string]$State, [string]$Finding)
    [pscustomobject]@{ Item = $Item; State = $State; Finding = $Finding }
}

# Reads one named value and nothing else of the key; $null when the key or the value is not there.
function Get-RegistryValue {
    param([string]$Path, [string]$Name)
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $key) { return $null }
    $key.GetValue($Name, $null)
}

# The products that registered with the Security Center. Windows Server has none: the namespace is not there.
function Get-SecurityCenterProduct {
    param([string]$ClassName)
    @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName $ClassName -ErrorAction SilentlyContinue)
}

function Test-ProductOn {
    param($Product)
    ([uint32]$Product.productState -band 0xF000) -eq 0x1000
}

function ConvertTo-HotfixDate {
    param([string]$Text)
    $parsed = [datetime]::MinValue
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    if ([datetime]::TryParseExact($Text, [string[]]@('M/d/yyyy', 'yyyyMMdd'), $invariant, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed
    }
    # Old Windows versions wrote the date as a file time in hexadecimal.
    if ($Text -match '^[0-9a-fA-F]{16}$') {
        return [datetime]::FromFileTimeUtc([Convert]::ToInt64($Text, 16)).ToLocalTime()
    }
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem
$isServer = $os.ProductType -ne 1
$isDomainController = $os.ProductType -eq 2
$rows = New-Object System.Collections.Generic.List[object]

# --- Antivirus ---
try {
    $defenderGuid = '{D68DDC3A-831F-4FAE-9E44-DA132C1ACF46}'
    $mp = $null
    if (Get-Command -Name Get-MpComputerStatus -ErrorAction SilentlyContinue) {
        # It fails when Defender's service is stopped, as it is when another product is the antivirus.
        try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { $mp = $null }
    }
    $mode = if ($null -ne $mp) { [string]$mp.AMRunningMode } else { '' }
    $defenderIsTheAntivirus = $null -ne $mp -and ($mode -eq 'Normal' -or ($mode -eq '' -and $mp.AMServiceEnabled))
    $others = @(Get-SecurityCenterProduct 'AntiVirusProduct' | Where-Object { $_.instanceGuid -ne $defenderGuid })
    $othersOn = @($others | Where-Object { Test-ProductOn $_ })

    if ($defenderIsTheAntivirus) {
        $age = [int]$mp.AntivirusSignatureAge
        $problems = @()
        if (-not $mp.AntivirusEnabled) { $problems += 'the antivirus is off' }
        if (-not $mp.RealTimeProtectionEnabled) { $problems += 'real-time protection is OFF' }
        if ($age -gt $maxDefinitionAgeDays) { $problems += ('definitions are {0} days old' -f $age) }
        if ($problems.Count -gt 0) {
            $rows.Add((New-Row 'Antivirus' ('Microsoft Defender: ' + ($problems -join ', ')) 'FINDING'))
        } else {
            $rows.Add((New-Row 'Antivirus' ('Microsoft Defender: real-time protection on, definitions {0} days old' -f $age) 'ok'))
        }
    } elseif ($othersOn.Count -gt 0) {
        foreach ($product in $othersOn) {
            if (([uint32]$product.productState -band 0x00F0) -eq 0) {
                $rows.Add((New-Row 'Antivirus' ('{0}: on, up to date' -f $product.displayName) 'ok'))
            } else {
                $rows.Add((New-Row 'Antivirus' ('{0}: on, but its definitions are out of date' -f $product.displayName) 'FINDING'))
            }
        }
    } elseif ($mode -match 'Passive|EDR') {
        $rows.Add((New-Row 'Antivirus' ('Microsoft Defender is in the mode "{0}": another product is the antivirus, and Windows does not say which' -f $mode) 'unknown'))
    } elseif ($isServer -and $others.Count -eq 0) {
        $rows.Add((New-Row 'Antivirus' 'Microsoft Defender is not running; Windows Server does not register other products, so none can be seen' 'unknown'))
    } elseif ($others.Count -gt 0) {
        $names = ($others | ForEach-Object { $_.displayName }) -join ', '
        $rows.Add((New-Row 'Antivirus' ('no antivirus is on (registered, but off: {0})' -f $names) 'FINDING'))
    } else {
        $rows.Add((New-Row 'Antivirus' 'no antivirus is on' 'FINDING'))
    }
} catch {
    $rows.Add((New-Row 'Antivirus' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- Firewall, each profile ---
try {
    $otherFirewalls = @(Get-SecurityCenterProduct 'FirewallProduct' | Where-Object { Test-ProductOn $_ } | ForEach-Object { $_.displayName })
    # The active store is what is in force: the local settings with Group Policy over them.
    foreach ($fwProfile in @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | Sort-Object -Property Name)) {
        $item = 'Firewall, {0} profile' -f $fwProfile.Name
        if ([string]$fwProfile.Enabled -eq 'True') {
            $rows.Add((New-Row $item 'on' 'ok'))
        } elseif ($otherFirewalls.Count -gt 0) {
            $rows.Add((New-Row $item ('off; {0} is registered as the firewall and is on' -f ($otherFirewalls -join ', ')) 'ok'))
        } else {
            $rows.Add((New-Row $item 'OFF' 'FINDING'))
        }
    }
} catch {
    $rows.Add((New-Row 'Firewall' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- BitLocker on the system volume ---
try {
    $item = 'BitLocker on {0}' -f $env:SystemDrive
    $volume = $null
    # An edition without BitLocker has no such class; that the volume is not protected is the finding either way.
    try {
        $volume = Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter ("DriveLetter = '{0}'" -f $env:SystemDrive) -ErrorAction Stop
    } catch {
        $volume = $null
    }
    if ($null -eq $volume) {
        $rows.Add((New-Row $item 'not protected: BitLocker is not available on this computer' 'FINDING'))
    } elseif ([int]$volume.ProtectionStatus -eq 1) {
        $rows.Add((New-Row $item 'protection on' 'ok'))
    } elseif ([int]$volume.ProtectionStatus -eq 2) {
        $rows.Add((New-Row $item 'the volume is locked, so its protection cannot be read' 'unknown'))
    } elseif ([int]$volume.ConversionStatus -eq 0) {
        $rows.Add((New-Row $item 'not encrypted' 'FINDING'))
    } else {
        $rows.Add((New-Row $item 'encrypted or being encrypted, but protection is OFF (suspended, or never switched on)' 'FINDING'))
    }
} catch {
    $rows.Add((New-Row 'BitLocker' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- User Account Control ---
try {
    $policies = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $lua = Get-RegistryValue $policies 'EnableLUA'
    $consent = Get-RegistryValue $policies 'ConsentPromptBehaviorAdmin'
    if ($null -ne $lua -and [int]$lua -eq 0) {
        $rows.Add((New-Row 'User Account Control' 'OFF' 'FINDING'))
    } elseif ($null -ne $consent -and [int]$consent -eq 0) {
        $rows.Add((New-Row 'User Account Control' 'on, but administrators are elevated without a prompt' 'FINDING'))
    } else {
        $rows.Add((New-Row 'User Account Control' 'on' 'ok'))
    }
} catch {
    $rows.Add((New-Row 'User Account Control' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- SMB 1 ---
try {
    $server = 'off'
    try {
        if ((Get-SmbServerConfiguration -ErrorAction Stop).EnableSMB1Protocol) { $server = 'ON' }
    } catch {
        $server = 'not read (the Server service does not answer)'
    }
    # The SMB 1 client is the driver mrxsmb10; where the feature is removed, the driver is not there.
    $driver = Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name = 'mrxsmb10'"
    $client = if ($null -ne $driver -and $driver.StartMode -ne 'Disabled') { 'ON' } else { 'off' }
    $finding = if ($server -eq 'ON' -or $client -eq 'ON') { 'FINDING' } else { 'ok' }
    $rows.Add((New-Row 'SMB 1' ('server {0}, client {1}' -f $server, $client) $finding))
} catch {
    $rows.Add((New-Row 'SMB 1' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- Remote Desktop ---
try {
    # A policy setting, where there is one, wins over the computer's own.
    $tsPolicy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
    $deny = Get-RegistryValue $tsPolicy 'fDenyTSConnections'
    if ($null -eq $deny) { $deny = Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections' }
    $nla = Get-RegistryValue $tsPolicy 'UserAuthentication'
    if ($null -eq $nla) { $nla = Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' 'UserAuthentication' }
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'TermService'"
    if ($null -eq $deny -or [int]$deny -ne 0) {
        $rows.Add((New-Row 'Remote Desktop' 'off' 'ok'))
    } elseif ($null -eq $service -or $service.StartMode -eq 'Disabled') {
        $rows.Add((New-Row 'Remote Desktop' 'off (allowed in the settings, but the Remote Desktop service is disabled)' 'ok'))
    } elseif ($null -ne $nla -and [int]$nla -eq 1) {
        $rows.Add((New-Row 'Remote Desktop' 'on, with Network Level Authentication' 'ok'))
    } else {
        $rows.Add((New-Row 'Remote Desktop' 'on, WITHOUT Network Level Authentication' 'FINDING'))
    }
} catch {
    $rows.Add((New-Row 'Remote Desktop' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- Secure Boot ---
try {
    $secureBoot = Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
    if ($null -eq $secureBoot) {
        $rows.Add((New-Row 'Secure Boot' 'not available: the computer starts in legacy BIOS mode' 'FINDING'))
    } elseif ([int]$secureBoot -eq 1) {
        $rows.Add((New-Row 'Secure Boot' 'on' 'ok'))
    } else {
        $rows.Add((New-Row 'Secure Boot' 'OFF' 'FINDING'))
    }
} catch {
    $rows.Add((New-Row 'Secure Boot' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- The Guest account (and, further down, the built-in Administrator) ---
$accounts = @()
$accountsError = ''
if (-not $isDomainController) {
    try {
        $accounts = @(Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount = True')
    } catch {
        $accountsError = $_.Exception.Message
    }
}
if ($isDomainController) {
    $rows.Add((New-Row 'Guest account' 'not checked: on a domain controller the accounts are the domain''s' 'info'))
} elseif ($accountsError) {
    $rows.Add((New-Row 'Guest account' ('could not be read: ' + $accountsError) 'unknown'))
} else {
    # By its identifier, which ends in 501 whatever the account is called.
    $guest = $accounts | Where-Object { $_.SID -like 'S-1-5-21-*-501' } | Select-Object -First 1
    if ($null -eq $guest) {
        $rows.Add((New-Row 'Guest account' 'not there' 'ok'))
    } elseif ($guest.Disabled) {
        $rows.Add((New-Row 'Guest account' 'disabled' 'ok'))
    } else {
        $rows.Add((New-Row 'Guest account' ('ENABLED (named {0})' -f $guest.Name) 'FINDING'))
    }
}

# --- Automatic sign-in. Only the switch, the account's name and whether a password value exists are read:
# never the password itself.
try {
    $winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    if ([string](Get-RegistryValue $winlogon 'AutoAdminLogon') -eq '1') {
        $who = (@((Get-RegistryValue $winlogon 'DefaultDomainName'), (Get-RegistryValue $winlogon 'DefaultUserName')) | Where-Object { $_ }) -join '\'
        if (-not $who) { $who = 'an account that is not named' }
        $stored = (Get-Item -LiteralPath $winlogon).GetValueNames() -contains 'DefaultPassword'
        $where = if ($stored) { '; its password is stored in the registry as plain text' } else { '' }
        $rows.Add((New-Row 'Automatic sign-in' ('ON, as {0}{1}' -f $who, $where) 'FINDING'))
    } else {
        $rows.Add((New-Row 'Automatic sign-in' 'off' 'ok'))
    }
} catch {
    $rows.Add((New-Row 'Automatic sign-in' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- The last Windows update ---
try {
    $newest = $null
    foreach ($fix in @(Get-CimInstance -ClassName Win32_QuickFixEngineering)) {
        # The property as Windows stores it (month/day/year), not as PowerShell converts it by the computer's language.
        $date = ConvertTo-HotfixDate ([string]$fix.CimInstanceProperties['InstalledOn'].Value)
        if ($null -ne $date -and ($null -eq $newest -or $date -gt $newest.Date)) {
            $newest = [pscustomobject]@{ Date = $date; Id = $fix.HotFixID }
        }
    }
    if ($null -eq $newest) {
        $rows.Add((New-Row 'Last Windows update' 'Windows lists no installed update with a date' 'unknown'))
    } else {
        $days = [math]::Max(0, ((Get-Date).Date - $newest.Date.Date).Days)
        $state = '{0} days ago ({1}, {2})' -f $days, $newest.Date.ToString('yyyy-MM-dd'), $newest.Id
        $finding = if ($days -gt $maxUpdateAgeDays) { 'FINDING' } else { 'ok' }
        $rows.Add((New-Row 'Last Windows update' $state $finding))
    }
} catch {
    $rows.Add((New-Row 'Last Windows update' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

# --- Information only, from here on ---
if ($isDomainController) {
    $rows.Add((New-Row 'Built-in Administrator' 'not checked: on a domain controller the accounts are the domain''s' 'info'))
} elseif ($accountsError) {
    $rows.Add((New-Row 'Built-in Administrator' ('could not be read: ' + $accountsError) 'unknown'))
} else {
    $admin = $accounts | Where-Object { $_.SID -like 'S-1-5-21-*-500' } | Select-Object -First 1
    if ($null -eq $admin) {
        $rows.Add((New-Row 'Built-in Administrator' 'not there' 'info'))
    } else {
        $state = if ($admin.Disabled) { 'disabled' } else { 'enabled' }
        if ($admin.Name -ne 'Administrator') { $state += ' (named {0})' -f $admin.Name }
        $rows.Add((New-Row 'Built-in Administrator' $state 'info'))
    }
}

try {
    # The group by its identifier, since its name follows the language of Windows. Through ADSI, which also lists
    # members whose account is gone; Get-LocalGroupMember fails on those.
    $sid = New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $groupName = $sid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
    $group = [ADSI]('WinNT://./{0},group' -f $groupName)
    $members = @($group.psbase.Invoke('Members') | ForEach-Object {
            $path = [string]$_.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $_, $null)
            ($path -replace '^WinNT://', '' -split '/' | Select-Object -Last 2) -join '\'
        })
    $shown = @($members | Select-Object -First 6) -join ', '
    if ($members.Count -gt 6) { $shown += ', and {0} more' -f ($members.Count - 6) }
    $rows.Add((New-Row 'Local administrators' ('{0}: {1}' -f $members.Count, $shown) 'info'))
} catch {
    $rows.Add((New-Row 'Local administrators' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

try {
    $ppl = Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' 'RunAsPPL'
    $state = if ($null -ne $ppl -and ([int]$ppl -eq 1 -or [int]$ppl -eq 2)) { 'on' } else { 'off' }
    $rows.Add((New-Row 'LSA protection' $state 'info'))
} catch {
    $rows.Add((New-Row 'LSA protection' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

try {
    $reasons = @()
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $reasons += 'servicing' }
    if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $reasons += 'Windows Update' }
    # The list of files to replace counts only when something is in it: an empty one is left behind now and then.
    $renames = Get-RegistryValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' 'PendingFileRenameOperations'
    if (@($renames | Where-Object { $_ }).Count -gt 0) { $reasons += 'files to replace at the next start' }
    $state = if ($reasons.Count -gt 0) { 'yes ({0})' -f ($reasons -join ', ') } else { 'no' }
    $rows.Add((New-Row 'Restart pending' $state 'info'))
} catch {
    $rows.Add((New-Row 'Restart pending' ('could not be read: ' + $_.Exception.Message) 'unknown'))
}

Write-Output ('== Security posture of {0} ==' -f $env:COMPUTERNAME)
Write-Table $rows
Write-Output ''

$findings = @($rows | Where-Object { $_.Finding -eq 'FINDING' })
$unknown = @($rows | Where-Object { $_.Finding -eq 'unknown' })
$checked = @($rows | Where-Object { $_.Finding -ne 'info' }).Count
$tail = if ($unknown.Count -gt 0) { ' {0} could not be checked: {1}.' -f $unknown.Count, (($unknown | ForEach-Object { $_.Item }) -join '; ') } else { '' }
if ($findings.Count -gt 0) {
    Write-Output ('Result: {0} of {1} checks are findings: {2}.{3}' -f $findings.Count, $checked, (($findings | ForEach-Object { $_.Item }) -join '; '), $tail)
    exit 1
}
Write-Output ('Result: no finding in {0} checks.{1}' -f $checked, $tail)
exit 0
