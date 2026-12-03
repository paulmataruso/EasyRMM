<#
.SYNOPSIS
Enables a local user account that is disabled, so that it can be signed in with again.

.DESCRIPTION
EasyRMM built-in script win.users.enable-local-account. Changes the computer: the local account named with -UserName
is enabled. Its password, its group memberships and its files are not touched, and no restart is needed.
It refuses the built-in Guest account: enabling it lets anyone use the computer without a password.
With -WhatIf it only says what it would do.
Exit code 0: the account is enabled (or would be), or was enabled already.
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
$now = Get-Date

Write-Output ('Account:       {0}' -f $user.Name)
Write-Output ('Enabled:       {0}' -f $(if ($user.Enabled) { 'yes' } else { 'no' }))
Write-Output ('Last sign-in:  {0}' -f $(if ($null -ne $user.LastLogon) { $user.LastLogon.ToString('yyyy-MM-dd HH:mm') } else { 'never' }))
Write-Output ('Password set:  {0}' -f $(if ($null -ne $user.PasswordLastSet) { $user.PasswordLastSet.ToString('yyyy-MM-dd HH:mm') } else { 'never' }))
Write-Output ''

# The built-in Guest is known by the end of its SID: its name differs by language and can be changed.
if ($sid -match '^S-1-5-21-.+-501$') {
    Write-Output ('Result: the account {0} was NOT enabled: it is the built-in Guest account, and enabling it lets anyone use this computer without a password. No built-in script does that.' -f $user.Name)
    exit 1
}

# What stands in the way of a sign-in besides "disabled", and what makes an enabled account a risk.
$warnings = @()
if ($null -ne $user.AccountExpires -and $user.AccountExpires -lt $now) { $warnings += 'The account expired on {0}: it cannot sign in until that date is changed.' -f $user.AccountExpires.ToString('yyyy-MM-dd') }
if ($null -ne $user.PasswordExpires -and $user.PasswordExpires -lt $now) { $warnings += 'Its password expired on {0}: it must be changed at the next sign-in.' -f $user.PasswordExpires.ToString('yyyy-MM-dd') }
if ($null -eq $user.PasswordLastSet) { $warnings += 'Windows has no date for its password: either none was ever set, and then it can be signed in to at this computer''s screen with an empty password, or it must be changed at the next sign-in. Make sure it has a password.' }
if ($sid -match '^S-1-5-21-.+-500$') { $warnings += 'It is the built-in Administrator: full rights, and a name every attacker tries first.' }

if ($user.Enabled) {
    foreach ($warning in $warnings) { Write-Output ('Note: {0}' -f $warning) }
    Write-Output ('Result: nothing was changed: the account {0} is enabled already.' -f $user.Name)
    exit 0
}

if ($PSCmdlet.ShouldProcess(('the local account {0}' -f $user.Name), 'enable')) {
    Enable-LocalUser -SID $user.SID
    $after = Get-LocalUser -SID $user.SID
    if (-not $after.Enabled) {
        Write-Output ('Result: the account {0} is still disabled: Windows did not enable it.' -f $user.Name)
        exit 1
    }
    foreach ($warning in $warnings) { Write-Output ('Note: {0}' -f $warning) }
    Write-Output ('Result: the account {0} was enabled. Nothing else about it was changed.' -f $user.Name)
} else {
    foreach ($warning in $warnings) { Write-Output ('Note: {0}' -f $warning) }
    Write-Output ('Result: nothing was changed (dry run): the account {0} would be enabled.' -f $user.Name)
}
exit 0
