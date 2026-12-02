<#
.SYNOPSIS
Unlocks a domain user account that is locked out.

.DESCRIPTION
EasyRMM built-in script win.domain.unlock-user. Changes the directory: the lockout of one user account is lifted on a
domain controller, and that change replicates to the other domain controllers. The password is not touched, and
nothing on the computer itself is changed. With -WhatIf it only says what it would do.
Exit code 0: the account was unlocked (or would be), or it was not locked out; or this computer is not in a domain
or lacks the ActiveDirectory module. Exit code 1: the name is not an account name, the domain has no such user
account, or the account could not be unlocked.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $true)]
    [string]$SamAccountName
)

$ErrorActionPreference = 'Stop'

# With -WhatIf, loading a module would print a line for each alias it sets: load it with the dry run switched off.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    $WhatIfPreference = $true
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# A value made safe for an LDAP filter.
function ConvertTo-LdapValue {
    param([string]$Text)
    $Text.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')
}

# Whether the directory holds the account as locked out now. Bit 16 of the computed attribute says so, and takes the
# lockout duration that applies to the account into consideration; without it the lockout time is the next best thing.
function Test-LockedOut {
    param($User)
    $computed = $User.'msDS-User-Account-Control-Computed'
    if ($null -ne $computed) { return (([long]$computed -band 16) -ne 0) }
    ($null -ne $User.lockoutTime) -and ([long]$User.lockoutTime -gt 0)
}

# The argument is data. A sign-in name has none of the characters the directory forbids in one, which are also the
# ones a directory name or a search is built with; what remains is made safe for the search below.
if ($SamAccountName -notmatch '^[^"/\\\[\]:;|=,+*?<>\x00-\x1f]{1,64}$' -or $SamAccountName.Trim() -ne $SamAccountName) {
    Write-Output 'Result: what was given is not an account''s sign-in name, so nothing was changed; give the name alone, such as jdoe, without the domain and without any of " / \ [ ] : ; | = , + * ? < >.'
    exit 1
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $cs.PartOfDomain) {
    Write-Output 'Result: this computer is not in a domain, so there is no domain account to unlock.'
    exit 0
}
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Write-Output 'Result: the ActiveDirectory PowerShell module is not on this computer (a domain controller has it), so no account was unlocked.'
    exit 0
}
# Without this the module looks for a domain controller to make its AD: drive, and warns when that fails.
$env:ADPS_LoadDefaultDrive = '0'

# sAMAccountType 805306368 is an ordinary user account: no computer, no trust with another domain.
$filter = '(&(sAMAccountType=805306368)(sAMAccountName={0}))' -f (ConvertTo-LdapValue $SamAccountName)
$properties = 'lockoutTime', 'displayName', 'msDS-User-Account-Control-Computed'
try {
    $dryRun = [bool]$WhatIfPreference
    $WhatIfPreference = $false
    try { Import-Module -Name ActiveDirectory } finally { $WhatIfPreference = $dryRun }
    $domain = Get-ADDomain -Current LocalComputer
    # A domain controller changes its own copy of the directory. Any other computer asks the controller that holds
    # the PDC emulator role, to which every lockout is reported at once.
    $server = [string]$domain.PDCEmulator
    if ([int]$cs.DomainRole -ge 4) { $server = '{0}.{1}' -f $cs.DNSHostName, $cs.Domain }
    $user = @(Get-ADUser -LDAPFilter $filter -Properties $properties -Server $server) | Select-Object -First 1
} catch {
    Write-Output ('Result: the directory could not be read, so nothing was changed: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
if (-not $user) {
    Write-Output ('Result: the domain {0} has no user account with the sign-in name {1}; nothing was changed.' -f $domain.DNSRoot, $SamAccountName)
    exit 1
}

$account = [string]$user.SamAccountName
$locked = Test-LockedOut $user
Write-Output '== Account =='
Write-Pair 'Account' $account
if ($user.displayName) { Write-Pair 'Name' $user.displayName }
Write-Pair 'In the directory' $user.DistinguishedName
Write-Pair 'Asked' $server
if ($locked) {
    $since = 'unknown'
    if ($null -ne $user.lockoutTime -and [long]$user.lockoutTime -gt 0) { $since = [datetime]::FromFileTimeUtc([long]$user.lockoutTime).ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    Write-Pair 'Locked out' ('yes, since {0}' -f $since)
} else {
    Write-Pair 'Locked out' 'no'
}
Write-Output ''

if (-not $locked) {
    Write-Output ('Result: {0} is not locked out; nothing was changed.' -f $account)
    exit 0
}

if ($PSCmdlet.ShouldProcess(('{0} on {1}' -f $user.DistinguishedName, $server), 'unlock the account')) {
    try {
        Unlock-ADAccount -Identity $user.DistinguishedName -Server $server -Confirm:$false
        $after = @(Get-ADUser -LDAPFilter $filter -Properties $properties -Server $server) | Select-Object -First 1
    } catch {
        Write-Output ('Result: {0} could not be unlocked on {1}: {2}' -f $account, $server, $_.Exception.Message.Trim())
        exit 1
    }
    if (-not $after -or (Test-LockedOut $after)) {
        Write-Output ('Result: {0} was told to unlock {1}, but the directory still holds the account as locked out.' -f $server, $account)
        exit 1
    }
    Write-Output ('Result: {0} was unlocked on {1}; the change replicates to the other domain controllers.' -f $account, $server)
    exit 0
}
Write-Output ('Result: nothing was changed (dry run): {0} is locked out and would be unlocked on {1}.' -f $account, $server)
exit 0
