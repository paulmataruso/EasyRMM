<#
.SYNOPSIS
Shows each Windows Firewall profile and which one every connection uses, and fails when a profile does not protect.

.DESCRIPTION
EasyRMM built-in script win.security.firewall-check. Read-only.
Exit code 0: every profile is on and blocks inbound connections by default, or another firewall that registered
with Windows is on in its place.
Exit code 1: a profile is off or lets inbound connections in by default, and no other firewall is on.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The profiles of one policy store, by name. A store that cannot be read, or that holds nothing (the Group Policy
# store of a computer no policy reaches), is an empty one.
function Get-ProfileMap {
    param([string]$Store)
    $map = @{}
    try {
        foreach ($entry in @(Get-NetFirewallProfile -PolicyStore $Store -ErrorAction Stop)) { $map[[string]$entry.Name] = $entry }
    } catch {
        $map = @{}
    }
    $map
}

# Other firewalls that registered with the Security Center (client Windows only) and are on.
$otherFirewalls = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName FirewallProduct -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{ Name = $_.displayName; On = (([uint32]$_.productState -band 0xF000) -eq 0x1000) }
    })
$othersOn = @($otherFirewalls | Where-Object { $_.On } | ForEach-Object { $_.Name } | Sort-Object -Unique)

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'mpssvc'"
$active = $null
$failure = ''
try {
    # The active store is what is in force: the local settings with policy over them.
    $active = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | Sort-Object -Property Name)
} catch {
    $failure = $_.Exception.Message.Trim()
}
if ($null -eq $active -or $active.Count -eq 0) {
    $serviceState = if ($null -eq $service) { 'not installed' } else { $service.State.ToLower() }
    if (-not $failure) { $failure = 'no profile was returned' }
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: Windows Firewall does not answer (its service is {0}); {1} is registered as the firewall and is on.' -f $serviceState, ($othersOn -join ', '))
        exit 0
    }
    Write-Output ('Result: Windows Firewall does not answer (its service is {0}) and no other firewall is registered. Windows says: {1}' -f $serviceState, $failure)
    exit 1
}

$local = Get-ProfileMap 'PersistentStore'
$policy = Get-ProfileMap 'RSOP'

# Which profile each connection uses. Windows calls the domain profile of a connection "DomainAuthenticated".
$connections = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Sort-Object -Property InterfaceAlias | ForEach-Object {
        $category = [string]$_.NetworkCategory
        [pscustomobject]@{
            Connection = $_.InterfaceAlias
            Network    = $_.Name
            Profile    = if ($category -eq 'DomainAuthenticated') { 'Domain' } else { $category }
        }
    })

$problems = @()
$rows = @($active | ForEach-Object {
        $name = [string]$_.Name
        $on = [string]$_.Enabled -eq 'True'
        $inbound = [string]$_.DefaultInboundAction
        $fromPolicy = $policy[$name]
        $source = if ($null -ne $fromPolicy -and [string]$fromPolicy.Enabled -ne 'NotConfigured') {
            'Group Policy'
        } elseif ($null -ne $local[$name] -and [string]$local[$name].Enabled -eq [string]$_.Enabled) {
            'local setting'
        } else {
            'management software (neither local nor Group Policy)'
        }
        $usedBy = @($connections | Where-Object { $_.Profile -eq $name } | ForEach-Object { $_.Connection })
        $use = if ($usedBy.Count -gt 0) { 'in use by ' + ($usedBy -join ', ') } else { 'not in use now' }
        if (-not $on) {
            $problems += 'the {0} profile is OFF ({1})' -f $name, $use
        } elseif ($inbound -eq 'Allow') {
            $problems += 'the {0} profile lets inbound connections in by default ({1})' -f $name, $use
        }
        [pscustomobject]@{
            Profile            = $name
            State              = if ($on) { 'on' } else { 'OFF' }
            'Inbound default'  = if ($inbound -eq 'Allow') { 'ALLOW' } else { $inbound.ToLower() }
            'Outbound default' = ([string]$_.DefaultOutboundAction).ToLower()
            'Set by'           = $source
            'In use'           = if ($usedBy.Count -gt 0) { $usedBy -join ', ' } else { '-' }
        }
    })

Write-Output '== Windows Firewall profiles =='
Write-Table $rows
Write-Output ''

Write-Output '== Connections =='
if ($connections.Count -eq 0) {
    Write-Output 'No network connection is up, or Windows does not say which profile it uses.'
} else {
    Write-Table $connections
}
Write-Output ''

if ($otherFirewalls.Count -gt 0) {
    Write-Output '== Other firewalls registered with Windows =='
    Write-Table @($otherFirewalls | ForEach-Object { [pscustomobject]@{ Product = $_.Name; State = if ($_.On) { 'on' } else { 'off' } } })
    Write-Output ''
}

if ($problems.Count -gt 0) {
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: {0}; {1} is registered as the firewall and is on in its place.' -f ($problems -join '; '), ($othersOn -join ', '))
        exit 0
    }
    Write-Output ('Result: {0}.' -f ($problems -join '; '))
    exit 1
}
$inUse = @($connections | ForEach-Object { $_.Profile } | Sort-Object -Unique)
$using = if ($inUse.Count -gt 0) { 'in use now: ' + ($inUse -join ', ') } else { 'no connection is up' }
Write-Output ('Result: Windows Firewall is on in all {0} profiles and blocks inbound connections by default ({1}).' -f $rows.Count, $using)
exit 0
