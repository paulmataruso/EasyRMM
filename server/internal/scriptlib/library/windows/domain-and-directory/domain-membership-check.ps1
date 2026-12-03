<#
.SYNOPSIS
Shows whether this computer is in a domain and tests its secure channel to the domain.

.DESCRIPTION
EasyRMM built-in script win.domain.membership-check. Read-only.
Exit code 0: the computer is not in a domain, or is a domain controller, or its secure channel works.
Exit code 1: the computer is in a domain and its secure channel is broken, or no domain controller can be found.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-22} {1}' -f ($Name + ':'), $Value)
}

# Whether the computer is joined to Microsoft Entra, from dsregcmd, whose field names are the same in every language.
function Get-EntraJoined {
    $tool = Join-Path $env:SystemRoot 'System32\dsregcmd.exe'
    if (-not (Test-Path -LiteralPath $tool)) { return 'unknown' }
    foreach ($line in (Invoke-Native -File $tool -Arguments @('/status'))) {
        if ($line -match '^\s*AzureAdJoined\s*:\s*(\S+)') {
            if ($Matches[1] -eq 'YES') { return 'yes' }
            return 'no'
        }
    }
    'unknown'
}

# A value made safe for an LDAP filter.
function ConvertTo-LdapValue {
    param([string]$Text)
    $Text.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')
}

# When the computer's account last changed its password, asked of the directory as the computer itself.
function Get-AccountPasswordTime {
    $searcher = New-Object -TypeName System.DirectoryServices.DirectorySearcher
    try {
        $searcher.Filter = '(&(objectCategory=computer)(sAMAccountName={0}$))' -f (ConvertTo-LdapValue $env:COMPUTERNAME)
        [void]$searcher.PropertiesToLoad.Add('pwdLastSet')
        $found = $searcher.FindOne()
        if ($null -eq $found) { return $null }
        $values = $found.Properties['pwdlastset']
        if ($null -eq $values -or $values.Count -eq 0) { return $null }
        $stamp = [long]$values[0]
        if ($stamp -le 0) { return $null }
        [datetime]::FromFileTime($stamp)
    } finally {
        $searcher.Dispose()
    }
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$entra = Get-EntraJoined

Write-Output '== Domain membership =='
Write-Pair 'Computer' $env:COMPUTERNAME

if (-not $cs.PartOfDomain) {
    Write-Pair 'Member of' ('workgroup ' + $cs.Workgroup)
    $entraText = switch ($entra) {
        'yes' { 'joined' }
        'no' { 'not joined' }
        default { 'unknown (dsregcmd gave no answer)' }
    }
    Write-Pair 'Microsoft Entra' $entraText
    Write-Output ''
    $also = switch ($entra) {
        'yes' { 'it is joined to Microsoft Entra' }
        'no' { 'it is not joined to Microsoft Entra either' }
        default { 'whether it is joined to Microsoft Entra could not be read' }
    }
    Write-Output ('Result: this computer is not in a domain (workgroup {0}); {1}.' -f $cs.Workgroup, $also)
    exit 0
}

$domain = $cs.Domain
$role = switch ([int]$cs.DomainRole) {
    1 { 'member workstation' }
    3 { 'member server' }
    4 { 'domain controller' }
    5 { 'domain controller, holder of the PDC emulator role' }
    default { 'role ' + $cs.DomainRole }
}
$netlogon = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters' -ErrorAction SilentlyContinue
# A site set by hand (SiteName) wins over the one the computer worked out (DynamicSiteName).
$site = 'unknown'
if ($netlogon -and $netlogon.PSObject.Properties['SiteName'] -and $netlogon.SiteName) {
    $site = $netlogon.SiteName
} elseif ($netlogon -and $netlogon.PSObject.Properties['DynamicSiteName'] -and $netlogon.DynamicSiteName) {
    $site = $netlogon.DynamicSiteName
}

Write-Pair 'Domain' $domain
Write-Pair 'Role' $role
Write-Pair 'Site' $site
$entraText = switch ($entra) {
    'yes' { 'joined as well (hybrid)' }
    'no' { 'not joined' }
    default { 'unknown (dsregcmd gave no answer)' }
}
Write-Pair 'Microsoft Entra' $entraText
Write-Output ''

if ([int]$cs.DomainRole -ge 4) {
    Write-Output ('Result: {0} is a domain controller of {1}; the test of a member''s secure channel does not apply to it, so run the Domain controller health check instead.' -f $env:COMPUTERNAME, $domain)
    exit 0
}

$nltest = Join-Path $env:SystemRoot 'System32\nltest.exe'
$located = $false
$controller = ''
$codes = @()
$verifyExit = 0
if (Test-Path -LiteralPath $nltest) {
    # The locator asks for a domain controller without signing in, so it answers even when the secure channel is broken.
    Write-Output '== Domain controller found (nltest /dsgetdc) =='
    $found = Invoke-Native -File $nltest -Arguments @('/dsgetdc:' + $domain)
    $located = ($script:NativeExit -eq 0)
    $found | Where-Object { $_.Trim() } | ForEach-Object { Write-Output $_ }
    if ($located) {
        foreach ($line in $found) {
            if ($line -match '\\\\([^\s\\]+)') {
                $controller = $Matches[1]
                break
            }
        }
    }
    Write-Output ''

    Write-Output '== Secure channel (nltest /sc_verify) =='
    $verify = Invoke-Native -File $nltest -Arguments @('/sc_verify:' + $domain)
    $verifyExit = $script:NativeExit
    $verify | Where-Object { $_.Trim() } | ForEach-Object { Write-Output $_ }
    # Each status is printed as "= <number> 0x<number> <NAME>" whatever the language; 0 is success.
    $codes = @($verify | ForEach-Object { if ($_ -match '=\s*(\d+)\s+0x[0-9A-Fa-f]+') { [long]$Matches[1] } })
} else {
    Write-Output '== Secure channel =='
    Write-Output 'This Windows has no nltest.exe; only PowerShell''s own test was made.'
}

$channelTest = $false
$channelError = ''
try {
    $channelTest = [bool](Test-ComputerSecureChannel)
} catch {
    $channelError = $_.Exception.Message
}
if ($channelError) {
    Write-Output ('Test-ComputerSecureChannel: failed: ' + $channelError)
} else {
    Write-Output ('Test-ComputerSecureChannel: ' + $channelTest)
}
Write-Output ''

$badCodes = @($codes | Where-Object { $_ -ne 0 } | Sort-Object -Unique)
$works = $channelTest -and ($badCodes.Count -eq 0) -and ($verifyExit -eq 0)

Write-Output '== Computer account =='
if ($works) {
    $changed = $null
    $changedError = ''
    try { $changed = Get-AccountPasswordTime } catch { $changedError = $_.Exception.Message.Trim() }
    if ($changed) {
        $age = [int][math]::Floor(((Get-Date) - $changed).TotalDays)
        Write-Pair 'Password changed' ('{0} ({1} days ago)' -f $changed.ToString('yyyy-MM-dd HH:mm'), $age)
    } elseif ($changedError) {
        Write-Pair 'Password changed' ('unknown (the directory could not be asked: {0})' -f $changedError)
    } else {
        Write-Pair 'Password changed' 'unknown (the directory did not return the computer''s account)'
    }
} else {
    Write-Pair 'Password changed' 'unknown (the directory cannot be asked without the secure channel)'
}
$disabled = $netlogon -and $netlogon.PSObject.Properties['DisablePasswordChange'] -and ([int]$netlogon.DisablePasswordChange -eq 1)
$maxAge = 30
if ($netlogon -and $netlogon.PSObject.Properties['MaximumPasswordAge']) { $maxAge = [int]$netlogon.MaximumPasswordAge }
if ($disabled) {
    Write-Pair 'Changes it' 'never: this computer is set not to change its password (DisablePasswordChange)'
} else {
    Write-Pair 'Changes it' ('by itself, every {0} days while it can reach the domain' -f $maxAge)
}
Write-Output ''

if ($works) {
    $via = ''
    if ($controller) { $via = ' (domain controller {0})' -f $controller }
    Write-Output ('Result: {0} is a member of {1} and its secure channel works{2}.' -f $env:COMPUTERNAME, $domain, $via)
    exit 0
}
# 1311: no logon server could be reached. 1355: the domain was not found.
$unreachable = (-not $located) -or (@($badCodes | Where-Object { $_ -eq 1311 -or $_ -eq 1355 }).Count -gt 0)
if ($unreachable) {
    Write-Output ('Result: no domain controller of {0} can be reached from {1}, so its secure channel does not work now; the computer may be away from its network.' -f $domain, $env:COMPUTERNAME)
    exit 1
}
$detail = ''
if ($badCodes.Count -gt 0) { $detail = ' (status {0})' -f ($badCodes -join ', ') }
Write-Output ('Result: the secure channel between {0} and {1} is broken{2}; domain sign-ins on this computer fail until the computer account is repaired or the computer is rejoined.' -f $env:COMPUTERNAME, $domain, $detail)
exit 1
