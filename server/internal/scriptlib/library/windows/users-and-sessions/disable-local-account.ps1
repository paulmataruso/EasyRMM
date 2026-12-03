<#
.SYNOPSIS
Disables a local user account, so that nobody can sign in with it. The account and its files are kept.

.DESCRIPTION
EasyRMM built-in script win.users.disable-local-account. Changes the computer: the local account named with -UserName
is disabled. Its password, its group memberships, its profile and its files are not touched, and no restart is needed.
It refuses when the account is the only enabled local administrator of a computer that is not in a domain: nobody
could administer the computer afterwards. With -WhatIf it only says what it would do.
Exit code 0: the account is disabled (or would be), or was disabled already.
Exit code 1: no such local account, the script refused, or Windows did.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$UserName = ''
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

# The SIDs of the members of the local administrators group. The group is found by its own SID (its name differs by
# language), and its members are read in a way that still works when one of them cannot be resolved to a name.
function Get-AdministratorSid {
    $groupName = ([System.Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
    $group = [ADSI]('WinNT://./{0},group' -f $groupName)
    foreach ($member in @($group.Invoke('Members'))) {
        $bytes = [byte[]]$member.GetType().InvokeMember('objectSid', 'GetProperty', $null, $member, $null)
        (New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value
    }
}

# The name may be given as name, .\name or COMPUTER\name.
$name = $UserName.Trim()
foreach ($prefix in '.\', ($env:COMPUTERNAME + '\')) {
    if ($name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { $name = $name.Substring($prefix.Length) }
}
if ($name -eq '') {
    Write-Output 'Result: nothing was changed: name the local account with -UserName.'
    exit 1
}
if ($name -match '["/\\\[\]:;|=,+*?<>]') {
    Write-Output ('Result: nothing was changed: "{0}" is not the name of a local account. Give the name alone, as the Local user accounts script lists it.' -f $UserName)
    exit 1
}

$computer = Get-CimInstance -ClassName Win32_ComputerSystem
if ($computer.DomainRole -ge 4) {
    Write-Output 'Result: nothing was changed: this computer is a domain controller, which has no local accounts.'
    exit 1
}

$users = @(Get-LocalUser | Sort-Object -Property Name)
$user = @($users | Where-Object { $_.Name -eq $name })
if ($user.Count -ne 1) {
    Write-Output ('This computer has no local account called "{0}". Its local accounts:' -f $name)
    Write-Table ($users | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Enabled = if ($_.Enabled) { 'yes' } else { 'no' } } })
    Write-Output ''
    Write-Output ('Result: nothing was changed: there is no local account called "{0}".' -f $name)
    exit 1
}
$user = $user[0]
$sid = $user.SID.Value

$administrators = @(Get-AdministratorSid)
$isAdministrator = $administrators -contains $sid
$otherAdministrators = @($users | Where-Object { $_.Enabled -and $_.SID.Value -ne $sid -and $administrators -contains $_.SID.Value } | ForEach-Object { $_.Name })

Write-Output ('Account:             {0}' -f $user.Name)
Write-Output ('Enabled:             {0}' -f $(if ($user.Enabled) { 'yes' } else { 'no' }))
Write-Output ('Last sign-in:        {0}' -f $(if ($null -ne $user.LastLogon) { $user.LastLogon.ToString('yyyy-MM-dd HH:mm') } else { 'never' }))
Write-Output ('Local administrator: {0}' -f $(if ($isAdministrator) { 'yes' } else { 'no' }))
Write-Output ''

if (-not $user.Enabled) {
    Write-Output ('Result: nothing was changed: the account {0} is disabled already.' -f $user.Name)
    exit 0
}

if ($isAdministrator -and $otherAdministrators.Count -eq 0 -and -not $computer.PartOfDomain) {
    Write-Output ('Result: the account {0} was NOT disabled: it is the only enabled local administrator, and this computer is not in a domain, so nobody could administer it afterwards. Enable or add another administrator first.' -f $user.Name)
    exit 1
}

# Explorer runs once in every session, under the account that owns it: a way to see that the account is in use now.
# Asking who owns a process changes nothing, so it is also asked in a dry run (-WhatIf:$false).
$sessions = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe'" | ForEach-Object {
    $owner = Invoke-CimMethod -InputObject $_ -MethodName GetOwner -WhatIf:$false
    if ($owner.ReturnValue -eq 0 -and $owner.User -eq $user.Name -and $owner.Domain -eq $env:COMPUTERNAME) { $_.SessionId }
} | Sort-Object -Unique)
if ($sessions.Count -gt 0) {
    Write-Output ('{0} is signed in right now (session {1}). Disabling the account does not end that session: sign the user out to end it.' -f $user.Name, ($sessions -join ', '))
    Write-Output ''
}

if ($PSCmdlet.ShouldProcess(('the local account {0}' -f $user.Name), 'disable')) {
    Disable-LocalUser -SID $user.SID
    $after = Get-LocalUser -SID $user.SID
    if ($after.Enabled) {
        Write-Output ('Result: the account {0} is still enabled: Windows did not disable it.' -f $user.Name)
        exit 1
    }
    Write-Output ('Result: the account {0} was disabled. Nothing else about it was changed.' -f $user.Name)
} else {
    Write-Output ('Result: nothing was changed (dry run): the account {0} would be disabled.' -f $user.Name)
}
exit 0
