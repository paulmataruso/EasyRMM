<#
.SYNOPSIS
Shows how this computer is joined: to Microsoft Entra, to a domain or to both, with its tenant, its device record and its device management.

.DESCRIPTION
EasyRMM built-in script win.domain.entra-join-status. Read-only.
Exit code 0: the join status was read, or this Windows has no dsregcmd. Exit code 1: dsregcmd gave no status.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-26} {1}' -f ($Name + ':'), $Value)
}

$tool = Join-Path $env:SystemRoot 'System32\dsregcmd.exe'
if (-not (Test-Path -LiteralPath $tool)) {
    Write-Output 'Result: this Windows has no dsregcmd.exe (Windows 10 and Windows Server 2016 and later have it), so there is no join to Microsoft Entra to report.'
    exit 0
}

# dsregcmd prints sections, each a box with a title, and under it lines of "Name : value".
# The names are the same in every language.
$lines = Invoke-Native -File $tool -Arguments @('/status')
$exit = $script:NativeExit
$fields = @{}
$sections = @{}
$section = ''
foreach ($line in $lines) {
    if ($line -match '^\|\s*(.+?)\s*\|\s*$') {
        $section = $Matches[1]
        continue
    }
    if ($line -match '^\s*(\S.*?)\s+:\s?(.*)$') {
        $name = $Matches[1]
        $value = $Matches[2].Trim()
        if (-not $fields.ContainsKey($name)) { $fields[$name] = $value }
        if (-not $sections.ContainsKey($section)) { $sections[$section] = New-Object -TypeName System.Collections.ArrayList }
        [void]$sections[$section].Add([pscustomobject]@{ Name = $name; Value = $value })
    }
}

if (-not $fields.ContainsKey('AzureAdJoined')) {
    Write-Output ('dsregcmd /status ended with exit code {0} and printed:' -f $exit)
    $lines | Where-Object { $_.Trim() } | Select-Object -First 40 | ForEach-Object { Write-Output ('  ' + $_) }
    Write-Output ''
    Write-Output 'Result: dsregcmd gave no join status, so nothing can be said about this computer''s join to Microsoft Entra.'
    exit 1
}

function Get-Field {
    param([string]$Name)
    if ($fields.ContainsKey($Name) -and $fields[$Name]) { return $fields[$Name] }
    ''
}

$entra = (Get-Field 'AzureAdJoined') -eq 'YES'
$domain = (Get-Field 'DomainJoined') -eq 'YES'
$domainName = Get-Field 'DomainName'
$kind = 'not joined to Microsoft Entra or to a domain'
if ($entra -and $domain) {
    $kind = 'hybrid joined (to a domain and to Microsoft Entra)'
} elseif ($entra) {
    $kind = 'Microsoft Entra joined'
} elseif ($domain) {
    $kind = 'domain joined only (not registered with Microsoft Entra)'
}

Write-Output '== Join =='
Write-Pair 'Computer' $env:COMPUTERNAME
Write-Pair 'Join' $kind
Write-Pair 'Microsoft Entra joined' (Get-Field 'AzureAdJoined')
Write-Pair 'Domain joined' (Get-Field 'DomainJoined')
if ($domainName) { Write-Pair 'Domain' $domainName }
# A join to an on-premises device registration service (AD FS), which few organisations have.
if ((Get-Field 'EnterpriseJoined') -eq 'YES') { Write-Pair 'On-premises registration' 'YES' }
Write-Output ''

if ($entra) {
    Write-Output '== Device =='
    Write-Pair 'Device ID' (Get-Field 'DeviceId')
    if ($fields.ContainsKey('DeviceAuthStatus')) { Write-Pair 'Device authentication' (Get-Field 'DeviceAuthStatus') }
    if ($fields.ContainsKey('DeviceCertificateValidity')) { Write-Pair 'Certificate valid' (Get-Field 'DeviceCertificateValidity') }
    if ($fields.ContainsKey('TpmProtected')) { Write-Pair 'Key kept in the TPM' (Get-Field 'TpmProtected') }
    Write-Output ''
    Write-Output '== Tenant =='
    Write-Pair 'Tenant' (Get-Field 'TenantName')
    Write-Pair 'Tenant ID' (Get-Field 'TenantId')
    $mdmUrl = Get-Field 'MdmUrl'
    if (-not $mdmUrl) { $mdmUrl = 'none (the tenant enrols no devices by itself)' }
    Write-Pair 'Tenant''s management URL' $mdmUrl
    Write-Output ''
} elseif ($domain -and $sections.ContainsKey('Diagnostic Data')) {
    # A domain computer that should have registered itself (hybrid join) and has not: dsregcmd says how far it got.
    Write-Output '== Registration with Microsoft Entra, as dsregcmd diagnoses it =='
    foreach ($pair in $sections['Diagnostic Data']) { Write-Pair $pair.Name $pair.Value }
    Write-Output ''
}

# Enrolment in device management (MDM, such as Intune) is kept in the registry, one key for each enrolment.
# Windows keeps keys of its own there too; an enrolment with a management service names the service and its address.
$enrolments = @()
$base = 'HKLM:\SOFTWARE\Microsoft\Enrollments'
if (Test-Path -LiteralPath $base) {
    $enrolments = @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue | ForEach-Object {
            $provider = [string]$_.GetValue('ProviderID')
            $address = [string]$_.GetValue('DiscoveryServiceFullURL')
            if ($provider -and $address) {
                [pscustomobject]@{ Provider = $provider; Account = [string]$_.GetValue('UPN'); Address = $address }
            }
        })
}
Write-Output '== Device management (MDM) =='
if ($enrolments.Count -eq 0) {
    Write-Output 'No enrolment with a management service was found.'
} else {
    foreach ($e in $enrolments) {
        Write-Pair 'Enrolled with' $e.Provider
        if ($e.Account) { Write-Pair 'Enrolled by' $e.Account }
        Write-Pair 'Service address' $e.Address
    }
}
Write-Output ''

Write-Output '== Users =='
Write-Output 'This script runs as SYSTEM, which has no user''s sign-in to report: whether a user''s work account is'
Write-Output 'registered on this computer, and whether a user holds a sign-in token for Microsoft Entra, shows only'
Write-Output 'when dsregcmd /status is run as that user.'
Write-Output ''

$managed = 'not enrolled in device management'
if ($enrolments.Count -gt 0) { $managed = 'enrolled in device management ({0})' -f (($enrolments | ForEach-Object { $_.Provider } | Sort-Object -Unique) -join ', ') }
if ($entra) {
    $tenant = Get-Field 'TenantName'
    if (-not $tenant) { $tenant = Get-Field 'TenantId' }
    $auth = ''
    if ($fields.ContainsKey('DeviceAuthStatus')) { $auth = '; device authentication: {0}' -f (Get-Field 'DeviceAuthStatus') }
    $what = 'Microsoft Entra joined'
    if ($domain) { $what = 'hybrid joined (domain {0})' -f $domainName }
    Write-Output ('Result: {0} is {1}, tenant {2}{3}; {4}.' -f $env:COMPUTERNAME, $what, $tenant, $auth, $managed)
} elseif ($domain) {
    Write-Output ('Result: {0} is joined to the domain {1} only, not to Microsoft Entra; {2}.' -f $env:COMPUTERNAME, $domainName, $managed)
} else {
    Write-Output ('Result: {0} is not joined to Microsoft Entra or to a domain; {1}.' -f $env:COMPUTERNAME, $managed)
}
exit 0
