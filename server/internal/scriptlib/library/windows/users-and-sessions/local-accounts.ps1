<#
.SYNOPSIS
Lists the computer's local user accounts: enabled or not, last sign-in, and when the password was set and expires.

.DESCRIPTION
EasyRMM built-in script win.users.local-accounts. Read-only. It shows no password and no password hash.
Exit code 0: the accounts were listed, or the computer is a domain controller, which has no local accounts.
Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-Time {
    param($Time)
    if ($null -eq $Time) { return 'never' }
    ([datetime]$Time).ToString('yyyy-MM-dd HH:mm')
}

# DomainRole 4 and 5 are the domain controllers. Their accounts are the domain's.
$computer = Get-CimInstance -ClassName Win32_ComputerSystem
if ($computer.DomainRole -ge 4) {
    Write-Output 'Result: this computer is a domain controller, which has no local accounts: its accounts are the domain''s.'
    exit 0
}

$users = @(Get-LocalUser | Sort-Object -Property Name)
if ($users.Count -eq 0) {
    Write-Output 'Result: Windows listed no local account.'
    exit 0
}

# Whether an account is locked out is not on what Get-LocalUser returns.
$locked = @{}
Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount = True' -ErrorAction SilentlyContinue | ForEach-Object { $locked[$_.SID] = [bool]$_.Lockout }

$now = Get-Date
$rows = @($users | ForEach-Object {
    $sid = $_.SID.Value
    $notes = @()
    # The built-in accounts are known by the end of their SID: their names differ by language and can be changed.
    if ($sid -match '^S-1-5-21-.+-500$') { $notes += 'built-in Administrator' }
    if ($sid -match '^S-1-5-21-.+-501$') { $notes += 'built-in Guest' }
    if ("$($_.PrincipalSource)" -eq 'MicrosoftAccount') { $notes += 'Microsoft account' }
    if ($locked[$sid]) { $notes += 'LOCKED OUT' }
    if ($null -ne $_.AccountExpires) {
        if ($_.AccountExpires -lt $now) { $notes += 'ACCOUNT EXPIRED ' + $_.AccountExpires.ToString('yyyy-MM-dd') } else { $notes += 'account expires ' + $_.AccountExpires.ToString('yyyy-MM-dd') }
    }
    # The account's "password not required" flag: Windows accepts an empty password for it whatever the password policy says.
    if ($_.Enabled -and -not $_.PasswordRequired) { $notes += 'empty password allowed' }

    # Without a date for the password there is no date for its expiry either.
    $expires = if ($null -eq $_.PasswordLastSet) { '-' } else { 'never' }
    if ($null -ne $_.PasswordExpires) {
        $expires = $_.PasswordExpires.ToString('yyyy-MM-dd HH:mm')
        if ($_.PasswordExpires -lt $now) { $expires += ' (EXPIRED)' }
    }
    $description = "$($_.Description)"
    if ($description.Length -gt 80) { $description = $description.Substring(0, 77) + '...' }
    [pscustomobject]@{
        Name               = $_.Name
        Enabled            = if ($_.Enabled) { 'yes' } else { 'no' }
        'Last sign-in'     = Format-Time $_.LastLogon
        'Password set'     = Format-Time $_.PasswordLastSet
        'Password expires' = $expires
        Notes              = $notes -join ', '
        Description        = $description
    }
})

Write-Output '== Local user accounts =='
Write-Table $rows
Write-Output ''
Write-Output 'Last sign-in is what this computer recorded itself.'
Write-Output '"Password set: never": no password was ever set, or the password must be changed at the next sign-in.'
if (@($rows | Where-Object { $_.Notes -match 'empty password allowed' }).Count -gt 0) {
    Write-Output '"Empty password allowed" is a flag on the account: it says what Windows would accept, not what the password is.'
}
Write-Output ''

$enabled = @($users | Where-Object { $_.Enabled })
$names = ''
if ($enabled.Count -gt 0 -and $enabled.Count -le 8) { $names = ': ' + (($enabled | ForEach-Object { $_.Name }) -join ', ') }
Write-Output ('Result: {0} local accounts, {1} enabled{2}.' -f $users.Count, $enabled.Count, $names)
exit 0
