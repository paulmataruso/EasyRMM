<#
.SYNOPSIS
Lists the user accounts of the domain that are locked out now and, on the controller that records it, where each lockout came from.

.DESCRIPTION
EasyRMM built-in script win.domain.locked-out-users. Read-only.
Exit code 0: the locked-out accounts were listed (or there are none), or this computer is not in a domain or lacks
the ActiveDirectory module. Exit code 1: the directory could not be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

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

$cs = Get-CimInstance -ClassName Win32_ComputerSystem
if (-not $cs.PartOfDomain) {
    Write-Output 'Result: this computer is not in a domain, so there is no directory to ask about locked-out accounts.'
    exit 0
}
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Write-Output 'Result: the ActiveDirectory PowerShell module is not on this computer (a domain controller has it), so the directory was not asked.'
    exit 0
}
# Without this the module looks for a domain controller to make its AD: drive, and warns when that fails.
$env:ADPS_LoadDefaultDrive = '0'

# Accounts that carry a lockout time. Whether the lockout still holds is for the directory to say, which knows the
# lockout duration that applies to each account: bit 16 of the computed attribute is "locked out now".
$filter = '(&(sAMAccountType=805306368)(lockoutTime>=1))'
$properties = 'lockoutTime', 'badPwdCount', 'badPasswordTime', 'displayName', 'msDS-User-Account-Control-Computed'
$asked = ''
$note = ''
try {
    Import-Module -Name ActiveDirectory
    $domain = Get-ADDomain -Current LocalComputer
    # Every lockout is reported at once to the controller that holds the PDC emulator role, so it knows best.
    $pdc = [string]$domain.PDCEmulator
    try {
        $candidates = @(Get-ADUser -LDAPFilter $filter -Properties $properties -Server $pdc)
        $asked = $pdc
    } catch {
        $note = 'The holder of the PDC emulator role, {0}, could not be asked ({1}); another domain controller was asked instead.' -f $pdc, $_.Exception.Message.Trim()
        $candidates = @(Get-ADUser -LDAPFilter $filter -Properties $properties)
        $asked = 'a domain controller of ' + $domain.DNSRoot
    }
} catch {
    Write-Output ('Result: the directory could not be read: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

$unsure = $false
$rows = @(foreach ($user in $candidates) {
        $computed = $user.'msDS-User-Account-Control-Computed'
        if ($null -eq $computed) {
            $unsure = $true
        } elseif (([long]$computed -band 16) -eq 0) {
            continue
        }
        $name = [string]$user.displayName
        if (-not $name) { $name = [string]$user.Name }
        [pscustomobject]@{
            Account               = $user.SamAccountName
            Name                  = $name
            'Locked since'        = Format-Stamp $user.lockoutTime
            'Failed attempts'     = $user.badPwdCount
            'Last failed attempt' = Format-Stamp $user.badPasswordTime
        }
    })
$rows = @($rows | Sort-Object -Property 'Locked since', Account -Descending)

Write-Output ('== User accounts of {0} that are locked out now ==' -f $domain.DNSRoot)
Write-Output ('Asked: {0}' -f $asked)
if ($note) { Write-Output $note }
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($rows | Select-Object -First 200)
    if ($rows.Count -gt 200) { Write-Output ('... and {0} more.' -f ($rows.Count - 200)) }
    Write-Output 'Failed attempts and the last failed attempt are as the controller that was asked counted them.'
    if ($unsure) { Write-Output 'The directory did not say whether each lockout still holds: accounts whose lockout has run out may be listed.' }
}
Write-Output ''

# Where a lockout came from is recorded only by the holder of the PDC emulator role, as event 4740 in its Security log.
$isHolder = ([int]$cs.DomainRole -ge 4) -and (($pdc -split '\.')[0] -eq $env:COMPUTERNAME)
if ($isHolder) {
    Write-Output '== Where the lockouts of the last 24 hours came from (event 4740 in this controller''s Security log) =='
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4740; StartTime = (Get-Date).AddHours(-24) } -MaxEvents 200 -ErrorAction SilentlyContinue)
    if ($events.Count -eq 0) {
        Write-Output 'No lockout was recorded in the last 24 hours (or the Security log does not reach back that far).'
    } else {
        $sources = @(foreach ($record in $events) {
                $values = @{}
                foreach ($node in ([xml]$record.ToXml()).GetElementsByTagName('Data')) {
                    $key = $node.GetAttribute('Name')
                    if ($key) { $values[$key] = $node.InnerText }
                }
                # In this event "TargetDomainName" holds the name of the computer the failed sign-ins came from.
                $from = [string]$values['TargetDomainName']
                if (-not $from) { $from = '(not recorded)' }
                [pscustomobject]@{
                    When              = $record.TimeCreated.ToString('yyyy-MM-dd HH:mm')
                    Account           = $values['TargetUserName']
                    'Locked out from' = $from
                }
            })
        Write-Table $sources
        if ($events.Count -ge 200) { Write-Output 'Only the newest 200 lockouts are shown.' }
    }
} else {
    Write-Output ('Where a lockout came from is recorded by the domain controller that holds the PDC emulator role, {0},' -f $pdc)
    Write-Output 'as event 4740 in its Security log: run this script on that controller to see it.'
}
Write-Output ''

if ($rows.Count -eq 0) {
    Write-Output ('Result: no user account of {0} is locked out.' -f $domain.DNSRoot)
    exit 0
}
$names = @($rows | Select-Object -First 10 | ForEach-Object { $_.Account }) -join ', '
if ($rows.Count -gt 10) { $names += ' and {0} more' -f ($rows.Count - 10) }
if ($rows.Count -eq 1) {
    Write-Output ('Result: 1 user account of {0} is locked out: {1}.' -f $domain.DNSRoot, $names)
} else {
    Write-Output ('Result: {0} user accounts of {1} are locked out: {2}.' -f $rows.Count, $domain.DNSRoot, $names)
}
exit 0
