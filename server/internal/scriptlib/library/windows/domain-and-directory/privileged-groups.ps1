<#
.SYNOPSIS
Lists who is in the domain's privileged groups, with the members of nested groups.

.DESCRIPTION
EasyRMM built-in script win.domain.privileged-groups. Read-only.
Exit code 0: the groups were listed, or this computer is not in a domain or lacks the ActiveDirectory module.
Exit code 1: the directory, or one of the groups, could not be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A value made safe for an LDAP filter.
function ConvertTo-LdapValue {
    param([string]$Text)
    $Text.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')
}

# The directory keeps these times as a count of 100-nanosecond steps since 1601.
function Format-Stamp {
    param($Stamp, [string]$Never)
    if ($null -eq $Stamp) { return $Never }
    $value = [long]$Stamp
    if ($value -le 0) { return $Never }
    [datetime]::FromFileTimeUtc($value).ToLocalTime().ToString('yyyy-MM-dd')
}

# The name of an account of another domain, which the directory holds only as a security identifier.
function Resolve-Identifier {
    param([string]$Identifier)
    try {
        (New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList $Identifier).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Identifier
    }
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $cs.PartOfDomain) {
    Write-Output 'Result: this computer is not in a domain, so there are no domain groups to list.'
    exit 0
}
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Write-Output 'Result: the ActiveDirectory PowerShell module is not on this computer (a domain controller has it), so the directory was not asked.'
    exit 0
}
# Without this the module looks for a domain controller to make its AD: drive, and warns when that fails.
$env:ADPS_LoadDefaultDrive = '0'

try {
    Import-Module -Name ActiveDirectory
    $domain = Get-ADDomain -Current LocalComputer
    $forest = Get-ADForest -Current LocalComputer
} catch {
    Write-Output ('Result: the directory could not be read: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
$domainSid = $domain.DomainSID.Value
$isRoot = ([string]$forest.RootDomain -eq [string]$domain.DNSRoot)

# The groups are found by their security identifiers, which are the same in every language; DnsAdmins has no fixed
# one and is found by its name, which is not translated. Enterprise Admins and Schema Admins exist in the forest's
# root domain only.
$wanted = @(
    @{ Label = 'Domain Admins'; Sid = $domainSid + '-512' }
    @{ Label = 'Enterprise Admins'; Sid = $domainSid + '-519'; RootOnly = $true }
    @{ Label = 'Schema Admins'; Sid = $domainSid + '-518'; RootOnly = $true }
    @{ Label = 'Administrators'; Sid = 'S-1-5-32-544' }
    @{ Label = 'Account Operators'; Sid = 'S-1-5-32-548' }
    @{ Label = 'Server Operators'; Sid = 'S-1-5-32-549' }
    @{ Label = 'Print Operators'; Sid = 'S-1-5-32-550' }
    @{ Label = 'Backup Operators'; Sid = 'S-1-5-32-551' }
    @{ Label = 'Group Policy Creator Owners'; Sid = $domainSid + '-520' }
    @{ Label = 'DnsAdmins'; Account = 'DnsAdmins' }
)
$properties = 'sAMAccountName', 'displayName', 'userAccountControl', 'lastLogonTimestamp', 'pwdLastSet', 'memberOf', 'primaryGroupID', 'objectSid'
$most = 200
$accounts = @{}
$listed = 0
$unread = New-Object -TypeName System.Collections.ArrayList

Write-Output ('Domain: {0}' -f $domain.DNSRoot)
Write-Output ''
foreach ($want in $wanted) {
    if ($want.RootOnly -and -not $isRoot) {
        Write-Output ('== {0} ==' -f $want.Label)
        Write-Output ('This group belongs to the forest''s root domain, {0}: run this script on a domain controller of that domain.' -f $forest.RootDomain)
        Write-Output ''
        continue
    }
    try {
        $filter = '(sAMAccountName={0})' -f $want.Account
        if ($want.Sid) { $filter = '(objectSid={0})' -f $want.Sid }
        $group = @(Get-ADGroup -LDAPFilter $filter) | Select-Object -First 1
        if (-not $group) {
            Write-Output ('== {0} ==' -f $want.Label)
            Write-Output 'This domain has no such group.'
            Write-Output ''
            continue
        }
        $groupName = [string]$group.DistinguishedName
        $groupSid = [string]$group.SID
        # 1.2.840.113556.1.4.1941 follows membership through nested groups. An account can also be a member by having
        # the group as its primary group, which is recorded on the account, as the last number of the group's identifier.
        $search = '(memberOf:1.2.840.113556.1.4.1941:={0})' -f (ConvertTo-LdapValue $groupName)
        $primary = ''
        if ($groupSid.StartsWith($domainSid + '-')) {
            $primary = $groupSid.Split('-')[-1]
            $search = '(|{0}(primaryGroupID={1}))' -f $search, $primary
        }
        $members = @(Get-ADObject -LDAPFilter $search -Properties $properties)
        # The same for the groups nested in it: the accounts that have one of those as their primary group.
        $nested = @($members | Where-Object { $_.ObjectClass -eq 'group' -and $_.objectSid -and ([string]$_.objectSid).StartsWith($domainSid + '-') } | ForEach-Object { '(primaryGroupID={0})' -f ([string]$_.objectSid).Split('-')[-1] })
        if ($nested.Count -gt 0) {
            $known = @{}
            foreach ($member in $members) { $known[[string]$member.DistinguishedName] = $true }
            $members += @(Get-ADObject -LDAPFilter ('(|{0})' -f ($nested -join '')) -Properties $properties | Where-Object { -not $known.ContainsKey([string]$_.DistinguishedName) })
        }
    } catch {
        Write-Output ('== {0} ==' -f $want.Label)
        Write-Output ('Could not be read: {0}' -f $_.Exception.Message.Trim())
        Write-Output ''
        [void]$unread.Add($want.Label)
        continue
    }

    $rows = @(foreach ($member in $members) {
            $class = [string]$member.ObjectClass
            $type = switch ($class) {
                'user' { 'user' }
                'computer' { 'computer' }
                'group' { 'group' }
                'foreignSecurityPrincipal' { 'from another domain' }
                'msDS-GroupManagedServiceAccount' { 'service account' }
                'msDS-ManagedServiceAccount' { 'service account' }
                default { $class }
            }
            $order = switch ($type) {
                'user' { 1 }
                'service account' { 2 }
                'computer' { 3 }
                'from another domain' { 4 }
                'group' { 6 }
                default { 5 }
            }
            $account = [string]$member.sAMAccountName
            if (-not $account) { $account = [string]$member.Name }
            if ($class -eq 'foreignSecurityPrincipal') { $account = Resolve-Identifier ([string]$member.Name) }
            $how = 'nested'
            if ($member.memberOf -contains $groupName) {
                $how = 'direct'
            } elseif ($primary -and ([string]$member.primaryGroupID -eq $primary)) {
                $how = 'primary group'
            }
            # Only accounts have these; a group or an account of another domain has blanks.
            $enabled = ''
            $seen = ''
            $set = ''
            $keeps = ''
            if ($null -ne $member.userAccountControl) {
                $flags = [long]$member.userAccountControl
                $enabled = 'yes'
                if (($flags -band 2) -ne 0) { $enabled = 'no' }
                $keeps = 'no'
                if (($flags -band 65536) -ne 0) { $keeps = 'yes' }
                $seen = Format-Stamp $member.lastLogonTimestamp 'never'
                $set = Format-Stamp $member.pwdLastSet 'to be changed'
                $accounts[[string]$member.DistinguishedName] = [pscustomobject]@{ Enabled = $enabled; Keeps = $keeps }
            }
            [pscustomobject]@{
                Account                  = $account
                Name                     = [string]$member.displayName
                Type                     = $type
                Member                   = $how
                Enabled                  = $enabled
                'Last sign-in'           = $seen
                'Password set'           = $set
                'Password never expires' = $keeps
                Order                    = $order
            }
        })
    $rows = @($rows | Sort-Object -Property Order, Account)
    $listed++

    $title = $want.Label
    if ([string]$group.Name -ne $want.Label) { $title = '{0}, here named {1}' -f $want.Label, $group.Name }
    $counted = '{0} members' -f $rows.Count
    if ($rows.Count -eq 1) { $counted = '1 member' }
    Write-Output ('== {0} ({1}) ==' -f $title, $counted)
    if ($rows.Count -eq 0) {
        Write-Output 'No members.'
    } else {
        Write-Table ($rows | Select-Object -First $most -Property Account, Name, Type, Member, Enabled, 'Last sign-in', 'Password set', 'Password never expires')
        if ($rows.Count -gt $most) { Write-Output ('... and {0} more.' -f ($rows.Count - $most)) }
    }
    Write-Output ''
}

$enabledCount = @($accounts.Values | Where-Object { $_.Enabled -eq 'yes' }).Count
$keepCount = @($accounts.Values | Where-Object { $_.Enabled -eq 'yes' -and $_.Keeps -eq 'yes' }).Count
$summary = '{0} privileged groups of {1} were listed, with {2} different accounts in them: {3} enabled, and {4} enabled with a password that never expires' -f $listed, $domain.DNSRoot, $accounts.Count, $enabledCount, $keepCount
if ($unread.Count -gt 0) {
    Write-Output ('Result: {0}; but these groups could not be read: {1}.' -f $summary, ($unread -join ', '))
    exit 1
}
Write-Output ('Result: {0}.' -f $summary)
exit 0
