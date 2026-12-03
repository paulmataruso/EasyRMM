<#
.SYNOPSIS
Lists the members of the computer's local administrators group, and where each comes from.

.DESCRIPTION
EasyRMM built-in script win.users.local-administrators. Read-only.
The group is found by its SID (S-1-5-32-544), so the script works whatever language Windows is in, and its members are
read in a way that still works when one of them can no longer be resolved to a name: that member is shown by its SID.
Exit code 0: the members were listed. Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The members of a local group, each with its SID, its class and its name as DOMAIN\name ('' when Windows cannot
# resolve the SID). Get-LocalGroupMember fails on the whole group when one member cannot be resolved; this does not.
function Get-GroupMember {
    param([string]$GroupName)
    $group = [ADSI]('WinNT://./{0},group' -f $GroupName)
    foreach ($member in @($group.Invoke('Members'))) {
        $type = $member.GetType()
        $path = [string]$type.InvokeMember('ADsPath', 'GetProperty', $null, $member, $null)
        $class = [string]$type.InvokeMember('Class', 'GetProperty', $null, $member, $null)
        $bytes = [byte[]]$type.InvokeMember('objectSid', 'GetProperty', $null, $member, $null)
        $sid = (New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value
        # WinNT://DOMAIN/name, WinNT://WORKGROUP/COMPUTER/name, or WinNT://S-1-5-21-... when the SID has no name.
        $parts = @($path -replace '^WinNT://', '' -split '/')
        $name = ''
        if ($parts.Count -ge 2) { $name = $parts[-2] + '\' + $parts[-1] }
        [pscustomobject]@{ Sid = $sid; Class = $class; Name = $name }
    }
}

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
$isDomainController = $computer.DomainRole -ge 4
$groupName = ([System.Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]

# The computer's own accounts, by SID. A domain controller has none: there the group is the domain's.
$localUsers = @{}
$machineSid = ''
if (-not $isDomainController) {
    foreach ($user in @(Get-LocalUser)) {
        $localUsers[$user.SID.Value] = $user
        $machineSid = $user.SID.AccountDomainSid.Value
    }
}

$members = @(Get-GroupMember -GroupName $groupName)
$rows = @($members | ForEach-Object {
    $sid = $_.Sid
    $resolved = $_.Name -ne ''
    # Where a member comes from is read off its SID, which is there even when its name is not.
    $from = 'built-in'
    $order = 4
    $enabled = '-'
    $notes = @()
    if ($machineSid -ne '' -and $sid.StartsWith($machineSid + '-')) {
        $from = 'local'
        $order = 0
        if ($localUsers.ContainsKey($sid)) {
            $enabled = if ($localUsers[$sid].Enabled) { 'yes' } else { 'no' }
        }
        if ($sid.EndsWith('-500')) { $notes += 'built-in Administrator' }
    } elseif ($sid.StartsWith('S-1-5-21-')) {
        $from = 'domain'
        $order = 1
        if ($resolved) { $from = 'domain ' + $_.Name.Split('\')[0] }
    } elseif ($sid.StartsWith('S-1-12-1-')) {
        $from = 'Microsoft Entra'
        $order = 2
    } elseif ($sid.StartsWith('S-1-11-')) {
        $from = 'Microsoft account'
        $order = 3
    }
    if (-not $resolved) { $notes += 'name not resolved' }
    # Windows calls a member it cannot resolve a user; what it is, is not known.
    $type = 'unknown'
    if ($resolved) { $type = $_.Class.ToLowerInvariant() }
    [pscustomobject]@{
        Order   = $order
        Member  = if ($resolved) { $_.Name } else { $sid }
        Type    = $type
        From    = $from
        Enabled = $enabled
        SID     = $sid
        Notes   = $notes -join ', '
    }
} | Sort-Object -Property Order, Member | Select-Object -Property Member, Type, From, Enabled, SID, Notes)

Write-Output ('== Members of the local administrators group ({0}) ==' -f $groupName)
if ($isDomainController) {
    Write-Output 'This computer is a domain controller: the group is the domain''s built-in administrators group.'
}
if ($rows.Count -eq 0) {
    Write-Output 'The group has no members.'
    Write-Output ''
    Write-Output 'Result: the local administrators group has no members.'
    exit 0
}
Write-Table $rows
Write-Output ''
Write-Output 'Enabled is known for this computer''s own user accounts only. The members of a group that is a member are not listed.'
if (@($rows | Where-Object { $_.Notes -match 'not resolved' }).Count -gt 0) {
    Write-Output 'A member shown by its SID has no name here: its account was deleted, or its domain or Microsoft Entra cannot be asked.'
}
Write-Output ''

$local = @($rows | Where-Object { $_.From -eq 'local' })
$parts = @('{0} local ({1} enabled)' -f $local.Count, @($local | Where-Object { $_.Enabled -eq 'yes' }).Count)
$domain = @($rows | Where-Object { $_.From -like 'domain*' }).Count
$entra = @($rows | Where-Object { $_.From -eq 'Microsoft Entra' }).Count
$other = $rows.Count - $local.Count - $domain - $entra
$unresolved = @($rows | Where-Object { $_.Notes -match 'not resolved' }).Count
if ($domain -gt 0) { $parts += '{0} from a domain' -f $domain }
if ($entra -gt 0) { $parts += '{0} from Microsoft Entra' -f $entra }
if ($other -gt 0) { $parts += '{0} other' -f $other }
if ($unresolved -gt 0) { $parts += '{0} shown by SID only' -f $unresolved }
Write-Output ('Result: {0} members of the local administrators group: {1}.' -f $rows.Count, ($parts -join ', '))
exit 0
