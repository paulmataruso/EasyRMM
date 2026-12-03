<#
.SYNOPSIS
Lists the enabled user accounts of the domain that have not signed in for a number of days, or never.

.DESCRIPTION
EasyRMM built-in script win.domain.stale-users. Read-only.
Exit code 0: the accounts were listed, or this computer is not in a domain or lacks the ActiveDirectory module.
Exit code 1: the directory could not be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(30, 3650)]
    [int]$Days = 90,

    [ValidateRange(1, 1000)]
    [int]$Top = 200
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A time of the directory as universal time; nothing for a time that was never set.
function ConvertTo-Utc {
    param($When)
    if ($null -eq $When) { return $null }
    $utc = ([datetime]$When).ToUniversalTime()
    if ($utc.Year -lt 1980) { return $null }
    $utc
}

# The directory keeps the last sign-in as a count of 100-nanosecond steps since 1601; nothing or 0 is "never".
function ConvertFrom-Stamp {
    param($Stamp)
    if ($null -eq $Stamp) { return $null }
    $value = [long]$Stamp
    if ($value -le 0) { return $null }
    [datetime]::FromFileTimeUtc($value)
}

function Format-When {
    param($Utc)
    if ($null -eq $Utc) { return 'never' }
    $Utc.ToLocalTime().ToString('yyyy-MM-dd')
}

# Where an object lies, from its distinguished name: the containers above it, outermost first.
function Get-Container {
    param([string]$DistinguishedName)
    $parts = @([regex]::Split($DistinguishedName, '(?<!\\),'))
    if ($parts.Count -lt 2) { return '' }
    $names = @($parts[1..($parts.Count - 1)] | Where-Object { $_ -notmatch '^DC=' } | ForEach-Object { ($_ -replace '^[A-Za-z]+=', '') -replace '\\(.)', '$1' })
    if ($names.Count -eq 0) { return '(top of the domain)' }
    [array]::Reverse($names)
    $names -join '/'
}

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $cs.PartOfDomain) {
    Write-Output 'Result: this computer is not in a domain, so there is no directory to ask about user accounts.'
    exit 0
}
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Write-Output 'Result: the ActiveDirectory PowerShell module is not on this computer (a domain controller has it), so the directory was not asked.'
    exit 0
}
# Without this the module looks for a domain controller to make its AD: drive, and warns when that fails.
$env:ADPS_LoadDefaultDrive = '0'

$cutoff = (Get-Date).AddDays(-$Days)
try {
    Import-Module -Name ActiveDirectory
    $domain = Get-ADDomain -Current LocalComputer
    # Enabled user accounts whose last sign-in is before the cutoff, or that never signed in and are older than it.
    # sAMAccountType 805306368 is an ordinary user account: no computer, no trust with another domain.
    # 1.2.840.113556.1.4.803 compares bits: bit 2 of userAccountControl is "disabled".
    $filter = '(&(sAMAccountType=805306368)(!(userAccountControl:1.2.840.113556.1.4.803:=2))(|(lastLogonTimestamp<={0})(&(!(lastLogonTimestamp=*))(whenCreated<={1}))))' -f $cutoff.ToFileTimeUtc(), ($cutoff.ToUniversalTime().ToString('yyyyMMddHHmmss') + '.0Z')
    $found = @(Get-ADUser -LDAPFilter $filter -Properties lastLogonTimestamp, whenCreated, displayName, userAccountControl)
} catch {
    Write-Output ('Result: the directory could not be read: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

$rows = @(foreach ($user in $found) {
        $seen = ConvertFrom-Stamp $user.lastLogonTimestamp
        $sortKey = [datetime]::MinValue
        if ($seen) { $sortKey = $seen }
        $name = [string]$user.displayName
        if (-not $name) { $name = [string]$user.Name }
        # Bit 65536 of userAccountControl: the password never expires.
        $keeps = 'no'
        if (([long]$user.userAccountControl -band 65536) -ne 0) { $keeps = 'yes' }
        [pscustomobject]@{
            Account                  = $user.SamAccountName
            Name                     = $name
            'Last sign-in'           = Format-When $seen
            Created                  = Format-When (ConvertTo-Utc $user.whenCreated)
            'Password never expires' = $keeps
            'Where'                  = Get-Container $user.DistinguishedName
            SortKey                  = $sortKey
        }
    })
$rows = @($rows | Sort-Object -Property SortKey, Account)

Write-Output ('== Enabled user accounts of {0} with no sign-in since {1} ({2} days) ==' -f $domain.DNSRoot, $cutoff.ToString('yyyy-MM-dd'), $Days)
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First $Top -Property Account, Name, 'Last sign-in', Created, 'Password never expires', 'Where')
    if ($rows.Count -gt $Top) { Write-Output ('... and {0} more, signed in more recently than these.' -f ($rows.Count - $Top)) }
}
Write-Output ''
Write-Output 'The directory''s last sign-in date can be up to 14 days behind the real one, and it counts sign-ins to the'
Write-Output 'domain only: an account that is used for nothing but Microsoft 365 looks unused here.'
Write-Output ''

if ($rows.Count -eq 0) {
    Write-Output ('Result: every enabled user account of {0} has signed in within {1} days.' -f $domain.DNSRoot, $Days)
    exit 0
}
$never = @($rows | Where-Object { $_.'Last sign-in' -eq 'never' }).Count
$keeping = @($rows | Where-Object { $_.'Password never expires' -eq 'yes' }).Count
Write-Output ('Result: {0} enabled user accounts of {1} have not signed in for {2} days or more ({3} of them never); the password of {4} of them never expires.' -f $rows.Count, $domain.DNSRoot, $Days, $never, $keeping)
exit 0
