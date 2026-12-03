<#
.SYNOPSIS
Lists the zones of this DNS server, its forwarders, its scavenging settings and whether recursion is on.

.DESCRIPTION
EasyRMM built-in script win.server.dns-zones. Read-only.
Exit code 0: the settings were read; also when this computer is not a DNS server.
Exit code 1: the DNS Server service is installed but stopped, or cannot be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The most zones listed.
$maxZones = 200

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Reason {
    param($ErrorRecord)
    ("$($ErrorRecord.Exception.Message)" -replace '\s+', ' ').Trim()
}

function Format-Span {
    # A time span in days or hours.
    param($Span)
    if ($Span -isnot [timespan]) { return "$Span" }
    if ($Span.TotalDays -ge 1) { return '{0} d' -f [math]::Round($Span.TotalDays, 1) }
    '{0} h' -f [math]::Round($Span.TotalHours, 1)
}

# A role's own service may stop answering on the very computer this script is run on to find out why, and a time
# limit on the question itself does not hold for it. So each question is put on a second thread and waited for only
# so long; without an answer the check says so and ends, instead of waiting for its whole timeout.
$questionSeconds = 60
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false
$script:Waited = $questionSeconds

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question can be asked. An error of the command is thrown here as it is.
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $questionSeconds)
    $script:NoAnswer = $false
    $script:Waited = $Seconds
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        throw $cause
    } finally {
        $shell.Dispose()
    }
}

function Exit-NoAnswer {
    # The one way out when a question is not answered in time.
    param([string]$Asked, [string]$Consequence)
    Write-Output ('Result: Windows did not answer in {0} seconds ({1}), {2}. Look at the computer: the service may be stuck.' -f $script:Waited, $Asked, $Consequence)
    exit 1
}

$service = Get-Service -Name 'DNS' -ErrorAction SilentlyContinue
if ($null -eq $service) {
    Write-Output 'Result: this computer is not a DNS server (the DNS Server role is not installed), so there is nothing to list.'
    exit 0
}
if (-not (Get-Command -Name Get-DnsServerZone -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: the DNS Server role is installed, but its PowerShell cmdlets are not (the feature "DNS Server Tools"), so its settings cannot be read.'
    exit 1
}
if ($service.Status -ne 'Running') {
    Write-Output ('Result: the DNS Server service is {0}: no name is answered.' -f "$($service.Status)".ToLowerInvariant())
    exit 1
}

try {
    $all = @(Invoke-Question 'Get-DnsServerZone')
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the zones' 'so the zones could not be listed' }
} catch {
    Write-Output ('Result: the DNS server did not give its zones: {0}' -f (Get-Reason $_))
    exit 1
}
# Windows makes three reverse zones by itself (0, 127 and 255.in-addr.arpa); they say nothing about the server.
$zones = @($all | Where-Object { -not $_.IsAutoCreated } | Sort-Object -Property IsReverseLookupZone, ZoneName)
$automatic = $all.Count - $zones.Count

Write-Output '== Zones =='
if ($zones.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @()
    foreach ($zone in ($zones | Select-Object -First $maxZones)) {
        $kind = "$($zone.ZoneType)"
        if ($kind -eq 'Forwarder') { $kind = 'Conditional forwarder' }
        $stored = 'file'
        if ($zone.IsDsIntegrated) {
            $stored = 'Active Directory'
            if ("$($zone.ReplicationScope)" -ne '') { $stored += ' ({0})' -f $zone.ReplicationScope }
        } elseif ("$($zone.ZoneFile)" -ne '') {
            $stored = 'file ' + $zone.ZoneFile
        }
        $updates = switch ("$($zone.DynamicUpdate)") {
            'None' { 'none' }
            'Secure' { 'secure only' }
            'NonsecureAndSecure' { 'secure and nonsecure' }
            default { "$($zone.DynamicUpdate)" }
        }
        # Records of a zone are only removed as stale when aging is on for the zone; that is asked of primary zones.
        $aging = ''
        if ("$($zone.ZoneType)" -eq 'Primary') {
            try {
                $zoneAging = @(Invoke-Question 'Get-DnsServerZoneAging' @{ Name = $zone.ZoneName } 30) | Select-Object -First 1
                if ($script:NoAnswer) { Exit-NoAnswer ('asked for the aging of the zone {0}' -f $zone.ZoneName) 'so the zones could not be fully listed' }
                $aging = if ($zoneAging.AgingEnabled) { 'on' } else { 'off' }
            } catch {
                $aging = ''
            }
        }
        $notes = @()
        if ($zone.IsPaused) { $notes += 'PAUSED' }
        if ($zone.IsShutdown) { $notes += 'SHUT DOWN' }
        $masters = @($zone.MasterServers | ForEach-Object { "$_" } | Where-Object { $_ })
        if ($masters.Count -gt 0) { $notes += 'from ' + ($masters -join ', ') }
        $rows += [pscustomobject]@{
            Zone              = $zone.ZoneName
            Kind              = $kind
            Lookup            = if ($zone.IsReverseLookupZone) { 'reverse' } else { 'forward' }
            'Stored in'       = $stored
            'Dynamic updates' = $updates
            Signed            = if ($zone.IsSigned) { 'yes' } else { 'no' }
            Aging             = $aging
            Notes             = ($notes -join '; ')
        }
    }
    Write-Table $rows
    if ($zones.Count -gt $maxZones) { Write-Output ('... and {0} more zones.' -f ($zones.Count - $maxZones)) }
}
if ($automatic -gt 0) { Write-Output ('{0} zones that Windows makes by itself are not listed.' -f $automatic) }
Write-Output ''

Write-Output '== Server =='
# Each setting as the list shows it; the result line repeats the three that matter.
$forwarders = 'could not be read'
try {
    $forwarder = @(Invoke-Question 'Get-DnsServerForwarder') | Select-Object -First 1
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the forwarders' 'so the server''s settings could not be listed' }
    $addresses = @($forwarder.IPAddress | ForEach-Object { "$_" } | Where-Object { $_ })
    if ($addresses.Count -eq 0) {
        $forwarders = 'none (root hints are used)'
    } else {
        $hints = if ($forwarder.UseRootHint) { 'yes' } else { 'no' }
        $forwarders = '{0} (root hints when they do not answer: {1})' -f ($addresses -join ', '), $hints
    }
} catch {
    $forwarders = 'could not be read: ' + (Get-Reason $_)
}
Write-Output ('Forwarders:  {0}' -f $forwarders)

$recursion = 'could not be read'
try {
    $recursionSetting = @(Invoke-Question 'Get-DnsServerRecursion') | Select-Object -First 1
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the recursion setting' 'so the server''s settings could not be listed' }
    $recursion = if ($recursionSetting.Enable) { 'on' } else { 'off' }
} catch {
    $recursion = 'could not be read: ' + (Get-Reason $_)
}
Write-Output ('Recursion:   {0}' -f $recursion)

$scavenging = 'could not be read'
try {
    $setting = @(Invoke-Question 'Get-DnsServerScavenging') | Select-Object -First 1
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the scavenging settings' 'so the server''s settings could not be listed' }
    # An interval of zero means that the server never removes stale records by itself.
    $every = $setting.ScavengingInterval
    if ($every -is [timespan] -and $every.Ticks -gt 0) {
        $scavenging = 'every {0}' -f (Format-Span $every)
        $last = $setting.LastScavengeTime
        if ($last -is [datetime] -and $last.Year -gt 2000) { $scavenging += ', last on ' + $last.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
    } else {
        $scavenging = 'off'
    }
    $default = if ($setting.ScavengingState) { 'on' } else { 'off' }
    $scavenging += '; aging for new zones {0}, no-refresh {1}, refresh {2}' -f $default, (Format-Span $setting.NoRefreshInterval), (Format-Span $setting.RefreshInterval)
} catch {
    $scavenging = 'could not be read: ' + (Get-Reason $_)
}
Write-Output ('Scavenging:  {0}' -f $scavenging)
Write-Output ''

$kinds = @($zones | Group-Object -Property { "$($_.ZoneType)" } | Sort-Object -Property Count -Descending | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name.ToLowerInvariant() })
$inDirectory = @($zones | Where-Object { $_.IsDsIntegrated }).Count
$zoneText = '{0} zones' -f $zones.Count
if ($zones.Count -gt 0) { $zoneText += ' ({0}; {1} stored in Active Directory)' -f ($kinds -join ', '), $inDirectory }
Write-Output ('Result: {0}; forwarders: {1}; recursion: {2}; automatic scavenging: {3}.' -f $zoneText, $forwarders, $recursion, $scavenging)
exit 0
