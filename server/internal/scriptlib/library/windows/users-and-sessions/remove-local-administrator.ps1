<#
.SYNOPSIS
Removes a user or group from the computer's local administrators group. The account itself is kept.

.DESCRIPTION
EasyRMM built-in script win.users.remove-local-administrator. Changes the computer: the member named with -Member is
taken out of the local administrators group (found by its SID, S-1-5-32-544). The account, its other group
memberships and its files are not touched, and no restart is needed.
It refuses the built-in Administrator, and it refuses when the member is the only enabled local administrator of a
computer that is not in a domain: nobody could administer the computer afterwards.
With -WhatIf it only says what it would do.
Exit code 0: the member was removed (or would be), or is not a member.
Exit code 1: no member was named, the name fits more than one member, the script refused, or Windows did.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Member = ''
)

$ErrorActionPreference = 'Stop'

# -WhatIf also applies to the modules PowerShell loads on the way: load them first, with the preference off for that.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    Import-Module -Name Microsoft.PowerShell.LocalAccounts
    $WhatIfPreference = $true
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The members of a local group, each with its SID and its name as DOMAIN\name ('' when Windows cannot resolve the
# SID). Get-LocalGroupMember fails on the whole group when one member cannot be resolved; this does not.
function Get-GroupMember {
    param([string]$GroupName)
    $group = [ADSI]('WinNT://./{0},group' -f $GroupName)
    foreach ($entry in @($group.Invoke('Members'))) {
        $type = $entry.GetType()
        $path = [string]$type.InvokeMember('ADsPath', 'GetProperty', $null, $entry, $null)
        $bytes = [byte[]]$type.InvokeMember('objectSid', 'GetProperty', $null, $entry, $null)
        # WinNT://DOMAIN/name, WinNT://WORKGROUP/COMPUTER/name, or WinNT://S-1-5-21-... when the SID has no name.
        $parts = @($path -replace '^WinNT://', '' -split '/')
        $name = ''
        if ($parts.Count -ge 2) { $name = $parts[-2] + '\' + $parts[-1] }
        [pscustomobject]@{ Sid = (New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value; Name = $name }
    }
}

$wanted = $Member.Trim()
if ($wanted.StartsWith('.\')) { $wanted = $env:COMPUTERNAME + $wanted.Substring(1) }
if ($wanted -eq '') {
    Write-Output 'Result: nothing was changed: name the member with -Member, as name, DOMAIN\name or its SID.'
    exit 1
}
$bySid = $wanted -match '^S-1-\d+(-\d+)+$'
if (-not $bySid -and ($wanted -match '["/\[\]:;|=,+*?<>]' -or @($wanted.Split('\')).Count -gt 2 -or $wanted.StartsWith('\') -or $wanted.EndsWith('\'))) {
    Write-Output ('Result: nothing was changed: "{0}" is not a name, a DOMAIN\name or a SID.' -f $Member)
    exit 1
}

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
if ($computer.DomainRole -ge 4) {
    Write-Output 'Result: nothing was changed: this computer is a domain controller, and its administrators group is the domain''s. Change that group in Active Directory.'
    exit 1
}

$groupName = ([System.Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
$localUsers = @{}
Get-LocalUser | ForEach-Object { $localUsers[$_.SID.Value] = $_ }
$members = @(Get-GroupMember -GroupName $groupName)

Write-Output ('== Members of the local administrators group ({0}) now ==' -f $groupName)
Write-Table ($members | ForEach-Object {
    $enabled = '-'
    if ($localUsers.ContainsKey($_.Sid)) { $enabled = if ($localUsers[$_.Sid].Enabled) { 'yes' } else { 'no' } }
    [pscustomobject]@{
        Member          = if ($_.Name -ne '') { $_.Name } else { '(name not resolved)' }
        'Local account' = if ($localUsers.ContainsKey($_.Sid)) { 'yes' } else { 'no' }
        Enabled         = $enabled
        SID             = $_.Sid
    }
})
Write-Output ''

# A SID names one member. DOMAIN\name names one member. A bare name is this computer's own account first, and
# otherwise the one member with that name, whatever its domain.
if ($bySid) {
    $found = @($members | Where-Object { $_.Sid -eq $wanted })
} elseif ($wanted.Contains('\')) {
    $found = @($members | Where-Object { $_.Name -eq $wanted })
} else {
    $found = @($members | Where-Object { $_.Name -eq ($env:COMPUTERNAME + '\' + $wanted) })
    if ($found.Count -eq 0) { $found = @($members | Where-Object { $_.Name -ne '' -and $_.Name.Split('\')[-1] -eq $wanted }) }
}
if ($found.Count -eq 0) {
    Write-Output ('Result: nothing was changed: {0} is not a member of the local administrators group.' -f $wanted)
    exit 0
}
if ($found.Count -gt 1) {
    Write-Output ('Result: nothing was changed: more than one member is called {0} ({1}). Say which, as DOMAIN\name or by its SID.' -f $wanted, (($found | ForEach-Object { $_.Name }) -join ', '))
    exit 1
}
$target = $found[0]
$label = if ($target.Name -ne '') { $target.Name } else { $target.Sid }

# The built-in Administrator is known by the end of its SID. Windows itself does not let it leave the group.
if ($localUsers.ContainsKey($target.Sid) -and $target.Sid.EndsWith('-500')) {
    Write-Output ('Result: {0} was NOT removed: it is the built-in Administrator, which always belongs to the group. To keep it from being used, disable it.' -f $label)
    exit 1
}

# Who could still administer the computer afterwards: its own enabled accounts that stay in the group.
$remaining = @($members | Where-Object { $_.Sid -ne $target.Sid -and $localUsers.ContainsKey($_.Sid) -and $localUsers[$_.Sid].Enabled })
$targetCounts = $localUsers.ContainsKey($target.Sid) -and $localUsers[$target.Sid].Enabled
if ($targetCounts -and $remaining.Count -eq 0 -and -not $computer.PartOfDomain) {
    Write-Output ('Result: {0} was NOT removed: it is the only enabled local administrator, and this computer is not in a domain, so nobody could administer it afterwards. Enable or add another administrator first.' -f $label)
    exit 1
}

if ($PSCmdlet.ShouldProcess(('{0} in the local administrators group' -f $label), 'remove')) {
    Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member $target.Sid
    $after = @(Get-GroupMember -GroupName $groupName | Where-Object { $_.Sid -eq $target.Sid })
    if ($after.Count -gt 0) {
        Write-Output ('Result: {0} is still a member: Windows did not remove it.' -f $label)
        exit 1
    }
    Write-Output ('Result: {0} was removed from the local administrators group; {1} members are left. A session it has open keeps its rights until it signs out.' -f $label, ($members.Count - 1))
} else {
    Write-Output ('Result: nothing was changed (dry run): {0} would be removed from the local administrators group.' -f $label)
}
exit 0
