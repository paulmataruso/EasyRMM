<#
.SYNOPSIS
Lists the enabled users of the domain whose password expires within a number of days, and those whose password has expired already.

.DESCRIPTION
EasyRMM built-in script win.domain.passwords-expiring. Read-only. It reads when passwords expire, never a password.
Exit code 0: the accounts were listed, or this computer is not in a domain or lacks the ActiveDirectory module.
Exit code 1: the directory could not be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 14
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The directory keeps these times as a count of 100-nanosecond steps since 1601; nothing or 0 is "never".
function Format-Stamp {
    param($Stamp)
    if ($null -eq $Stamp) { return 'never' }
    $value = [long]$Stamp
    if ($value -le 0) { return 'never' }
    [datetime]::FromFileTimeUtc($value).ToLocalTime().ToString('yyyy-MM-dd HH:mm')
}

# The most rows of a table that are printed; the count of all is always given.
$most = 200
function Write-Capped {
    param($Rows)
    Write-Table ($Rows | Select-Object -First $most)
    if (@($Rows).Count -gt $most) { Write-Output ('... and {0} more.' -f (@($Rows).Count - $most)) }
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $cs.PartOfDomain) {
    Write-Output 'Result: this computer is not in a domain, so there is no directory to ask about passwords that expire.'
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
    # Enabled user accounts whose password can expire: bit 2 of userAccountControl is "disabled", bit 65536 "the
    # password never expires". When each password expires is worked out by the directory itself, in the attribute
    # msDS-UserPasswordExpiryTimeComputed, which honours fine-grained password policies; it cannot be searched for,
    # so every such account is read.
    $filter = '(&(sAMAccountType=805306368)(!(userAccountControl:1.2.840.113556.1.4.803:=2))(!(userAccountControl:1.2.840.113556.1.4.803:=65536)))'
    $users = @(Get-ADUser -LDAPFilter $filter -Properties 'msDS-UserPasswordExpiryTimeComputed', 'pwdLastSet', 'displayName')
} catch {
    Write-Output ('Result: the directory could not be read: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

$now = (Get-Date).ToUniversalTime()
$limit = $now.AddDays($Days)
# The largest time the directory can express means "never"; anything beyond the year 9999 is taken the same way.
$endOfTime = 2650467743999999999
$soon = New-Object -TypeName System.Collections.ArrayList
$expired = New-Object -TypeName System.Collections.ArrayList
$mustChange = New-Object -TypeName System.Collections.ArrayList
$unknown = 0
foreach ($user in $users) {
    $stamp = $user.'msDS-UserPasswordExpiryTimeComputed'
    if ($null -eq $stamp) {
        $unknown++
        continue
    }
    $value = [long]$stamp
    if ($value -ge $endOfTime) { continue }
    $name = [string]$user.displayName
    if (-not $name) { $name = [string]$user.Name }
    if ($value -le 0) {
        # No expiry time and no time of setting: the account must change its password at the next sign-in.
        [void]$mustChange.Add([pscustomobject]@{ Account = $user.SamAccountName; Name = $name })
        continue
    }
    $expires = [datetime]::FromFileTimeUtc($value)
    if ($expires -gt $limit) { continue }
    $row = [pscustomobject]@{
        Account        = $user.SamAccountName
        Name           = $name
        Expires        = $expires.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
        Days           = [int][math]::Floor([math]::Abs(($expires - $now).TotalDays))
        'Password set' = Format-Stamp $user.pwdLastSet
        SortKey        = $expires
    }
    if ($expires -le $now) { [void]$expired.Add($row) } else { [void]$soon.Add($row) }
}

Write-Output ('== Passwords in {0} that expire within {1} days ==' -f $domain.DNSRoot, $Days)
if ($soon.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Capped @($soon | Sort-Object -Property SortKey, Account | Select-Object -Property Account, Name, Expires, @{ Name = 'Days left'; Expression = { $_.Days } }, 'Password set')
}
Write-Output ''

Write-Output '== Passwords that have expired =='
if ($expired.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Capped @($expired | Sort-Object -Property SortKey, Account -Descending | Select-Object -Property Account, Name, @{ Name = 'Expired'; Expression = { $_.Expires } }, @{ Name = 'Days ago'; Expression = { $_.Days } }, 'Password set')
}
Write-Output ''

Write-Output '== Accounts that must change their password at the next sign-in =='
if ($mustChange.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Capped @($mustChange | Sort-Object -Property Account)
}
Write-Output ''
if ($unknown -gt 0) {
    Write-Output ('For {0} accounts the directory gave no expiry time; they are left out.' -f $unknown)
    Write-Output ''
}

$first = ''
if ($soon.Count -gt 0) {
    $next = @($soon | Sort-Object -Property SortKey, Account)[0]
    $first = ' (the first: {0}, {1})' -f $next.Account, $next.Expires
}
Write-Output ('Result: {0} has {1} enabled users whose password can expire; expiring within {2} days: {3}{4}; expired already: {5}; to be changed at the next sign-in: {6}.' -f $domain.DNSRoot, $users.Count, $Days, $soon.Count, $first, $expired.Count, $mustChange.Count)
exit 0
