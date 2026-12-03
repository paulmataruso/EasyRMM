<#
.SYNOPSIS
Shows what governs updates on this computer: the source, policy, deferrals, pause, active hours and Delivery Optimization.

.DESCRIPTION
EasyRMM built-in script win.updates.update-settings. Read-only.
Shows where updates come from (Windows Update or a WSUS server), what Group Policy and device management (MDM)
set, how automatic updating is set, deferrals and the target version, whether updates are paused, the active
hours, when Windows last searched for and last installed an update, and the Delivery Optimization mode.
It reads the settings only; it changes none of them.
Exit code 0 always, unless the registry cannot be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-26} {1}' -f ($Name + ':'), $Value)
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

# The values of a registry key as a table of names: empty when the key is not there.
function Get-KeyValue {
    param([string]$Path)
    $values = @{}
    $key = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -ne $key) {
        foreach ($name in $key.GetValueNames()) {
            if ($name) { $values[$name] = $key.GetValue($name) }
        }
    }
    $values
}

# The first place that sets a value wins: Group Policy, then device management, then the computer's own setting.
function Get-Setting {
    param([string]$Name, [hashtable[]]$Places, [string[]]$Labels)
    for ($i = 0; $i -lt $Places.Count; $i++) {
        if ($Places[$i].ContainsKey($Name)) { return [pscustomobject]@{ Value = $Places[$i][$Name]; From = $Labels[$i] } }
    }
}

function Format-UtcText {
    param([string]$Text)
    # Windows writes these moments as 2026-12-09T10:00:00Z.
    $moment = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($Text, [cultureinfo]::InvariantCulture, $styles, [ref]$moment)) { return $moment }
}

$policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
$policy = Get-KeyValue $policyPath
$policyAu = Get-KeyValue (Join-Path $policyPath 'AU')
$mdm = Get-KeyValue 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\Update'
# Device management keeps book-keeping values beside each setting; they are not settings.
foreach ($name in @($mdm.Keys)) { if ($name -match '_(ProviderSet|WinningProvider|ADMXInstanceData|LastWrite)$') { $mdm.Remove($name) } }
$own = Get-KeyValue 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
$state = Get-KeyValue 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UpdatePolicy\Settings'
$places = @($policy, $mdm, $own)
$labels = @('Group Policy', 'device management', 'set on this computer')

# --- Where updates come from ---
$services = @()
$agentError = ''
try {
    $manager = New-Object -ComObject Microsoft.Update.ServiceManager
    foreach ($service in $manager.Services) {
        $services += [pscustomobject]@{ Id = "$($service.ServiceID)".ToLowerInvariant(); Name = ConvertTo-Ascii "$($service.Name)"; Default = [bool]$service.IsDefaultAUService }
    }
} catch {
    $agentError = '0x{0:X8}' -f $_.Exception.HResult
}
$wsus = if ($policyAu['UseWUServer'] -eq 1 -and $policy['WUServer']) { ConvertTo-Ascii "$($policy['WUServer'])" } else { '' }
$default = @($services | Where-Object { $_.Default })
if ($wsus) {
    $source = 'the WSUS server {0} (Group Policy)' -f $wsus
} elseif ($default.Count -gt 0) {
    $source = $default[0].Name
} elseif ($agentError) {
    $source = 'not known: the update agent could not be asked ({0})' -f $agentError
} else {
    $source = 'Windows Update'
}
# 7971f918-...: Microsoft Update, which also brings updates for other Microsoft products such as Office.
$otherProducts = @($services | Where-Object { $_.Id -eq '7971f918-a847-4430-9279-4a52d1efe18d' }).Count -gt 0

Write-Output '== Where updates come from =='
Write-Pair 'Source' $source
if ($wsus -and $policy['WUStatusServer'] -and $policy['WUStatusServer'] -ne $policy['WUServer']) { Write-Pair 'Reports to' (ConvertTo-Ascii "$($policy['WUStatusServer'])") }
if ($policy['TargetGroupEnabled'] -eq 1 -and $policy['TargetGroup']) { Write-Pair 'WSUS computer group' (ConvertTo-Ascii "$($policy['TargetGroup'])") }
if ($policy['DoNotConnectToWindowsUpdateInternetLocations'] -eq 1) { Write-Pair 'Microsoft''s servers' 'not to be contacted (Group Policy)' }
if (-not $agentError) {
    Write-Pair 'Other Microsoft products' $(if ($otherProducts) { 'updated too (Microsoft Update is registered)' } else { 'not updated through Windows Update' })
}
Write-Output ''

# --- Automatic updating ---
$options = @{
    2 = 'tell before downloading'
    3 = 'download by itself, tell before installing'
    4 = 'download and install by itself, at the scheduled time'
    5 = 'the computer''s administrator chooses'
    7 = 'download by itself, tell before installing and before restarting'
}
$days = @('every day', 'Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday')
Write-Output '== Automatic updating =='
if ($policyAu['NoAutoUpdate'] -eq 1) {
    Write-Pair 'Automatic updates' 'switched off (Group Policy)'
} elseif ($policyAu.ContainsKey('AUOptions')) {
    $option = [int]$policyAu['AUOptions']
    Write-Pair 'Automatic updates' ('{0} (Group Policy, option {1})' -f $(if ($options.ContainsKey($option)) { $options[$option] } else { 'option not known' }), $option)
    if ($option -eq 4 -and $policyAu.ContainsKey('ScheduledInstallDay')) {
        $day = [int]$policyAu['ScheduledInstallDay']
        Write-Pair 'Scheduled' ('{0} at {1:00}:00' -f $(if ($day -ge 0 -and $day -le 7) { $days[$day] } else { 'day {0}' -f $day }), [int]$policyAu['ScheduledInstallTime'])
    }
} elseif ($mdm.ContainsKey('AllowAutoUpdate')) {
    Write-Pair 'Automatic updates' ('device management, AllowAutoUpdate {0}' -f $mdm['AllowAutoUpdate'])
} else {
    Write-Pair 'Automatic updates' 'not set by policy: Windows downloads and installs by itself'
}
if ($policyAu['NoAutoRebootWithLoggedOnUsers'] -eq 1) { Write-Pair 'Restart' 'not by itself while somebody is signed in (Group Policy)' }
Write-Output ''

# --- Deferrals, pause, active hours ---
Write-Output '== Deferral, pause and active hours =='
foreach ($kind in 'Quality', 'Feature') {
    $setting = Get-Setting ('Defer{0}UpdatesPeriodInDays' -f $kind) $places $labels
    $text = if ($null -ne $setting -and [int]$setting.Value -gt 0) { '{0} days ({1})' -f $setting.Value, $setting.From } else { 'not deferred' }
    Write-Pair ('{0} updates' -f $kind) $text
}
$version = Get-Setting 'TargetReleaseVersionInfo' $places $labels
if ($null -ne $version -and "$($version.Value)") {
    $product = Get-Setting 'ProductVersion' $places $labels
    Write-Pair 'Kept at version' ('{0} {1} ({2})' -f $(if ($null -ne $product) { ConvertTo-Ascii "$($product.Value)" } else { '' }), (ConvertTo-Ascii "$($version.Value)"), $version.From).Trim()
}
# Paused: the status Windows keeps (1 is paused), or an end of the pause that is still ahead.
$now = [DateTime]::UtcNow
$paused = @()
foreach ($kind in 'Quality', 'Feature') {
    $until = $null
    foreach ($name in ('Pause{0}UpdatesEndTime' -f $kind), 'PauseUpdatesExpiryTime') {
        if ($own.ContainsKey($name)) {
            $moment = Format-UtcText "$($own[$name])"
            if ($null -ne $moment -and $moment -gt $now -and ($null -eq $until -or $moment -gt $until)) { $until = $moment }
        }
    }
    if ($null -ne $until) {
        $paused += '{0} updates until {1}' -f $kind.ToLowerInvariant(), $until.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
    } elseif ($state[('Paused{0}Status' -f $kind)] -eq 1) {
        $paused += '{0} updates' -f $kind.ToLowerInvariant()
    }
}
Write-Pair 'Paused' $(if ($paused.Count -gt 0) { $paused -join '; ' } else { 'no' })
$start = Get-Setting 'ActiveHoursStart' $places $labels
$end = Get-Setting 'ActiveHoursEnd' $places $labels
if ($null -ne $start -and $null -ne $end) {
    Write-Pair 'Active hours' ('{0:00}:00 to {1:00}:00 ({2})' -f [int]$start.Value, [int]$end.Value, $start.From)
} else {
    Write-Pair 'Active hours' 'not set: Windows uses its own'
}
Write-Output ''

# --- What policy sets, value by value ---
$rows = @()
foreach ($name in ($policy.Keys | Sort-Object)) { $rows += [pscustomobject]@{ 'Set by' = 'Group Policy'; Name = $name; Value = ConvertTo-Ascii "$($policy[$name])" } }
foreach ($name in ($policyAu.Keys | Sort-Object)) { $rows += [pscustomobject]@{ 'Set by' = 'Group Policy'; Name = 'AU\' + $name; Value = ConvertTo-Ascii "$($policyAu[$name])" } }
foreach ($name in ($mdm.Keys | Sort-Object)) { $rows += [pscustomobject]@{ 'Set by' = 'device management'; Name = $name; Value = ConvertTo-Ascii "$($mdm[$name])" } }
Write-Output '== Update policy, value by value =='
if ($rows.Count -eq 0) {
    Write-Output 'None: neither Group Policy nor device management sets anything about updates.'
} else {
    Write-Table ($rows | Select-Object -First 80 | ForEach-Object {
            if ($_.Value.Length -gt 120) { $_.Value = $_.Value.Substring(0, 120) + ' ...' }
            $_
        })
    if ($rows.Count -gt 80) { Write-Output ('... and {0} more.' -f ($rows.Count - 80)) }
}
Write-Output ''

# --- What Windows last did. The update agent gives these moments in UTC. ---
Write-Output '== Activity =='
try {
    $results = (New-Object -ComObject Microsoft.Update.AutoUpdate).Results
    foreach ($pair in @(@('Last search for updates', $results.LastSearchSuccessDate), @('Last installation', $results.LastInstallationSuccessDate))) {
        $when = $pair[1]
        $text = if ($when -is [datetime] -and $when.Year -gt 2000) { [DateTime]::SpecifyKind($when, [DateTimeKind]::Utc).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } else { 'not known' }
        Write-Pair $pair[0] $text
    }
} catch {
    Write-Pair 'Last search for updates' ('the update agent could not be asked (0x{0:X8})' -f $_.Exception.HResult)
}
Write-Output ''

# --- Delivery Optimization: whether downloads are shared with other computers ---
$modes = @{
    '0' = 'no sharing: from Microsoft''s servers only'; 'cdnonly' = 'no sharing: from Microsoft''s servers only'; 'httponly' = 'no sharing: from Microsoft''s servers only'
    '1' = 'shares with computers on the local network'; 'lan' = 'shares with computers on the local network'
    '2' = 'shares with computers of its group'; 'group' = 'shares with computers of its group'
    '3' = 'shares with computers on the local network and on the internet'; 'internet' = 'shares with computers on the local network and on the internet'
    '99' = 'simple download, no sharing'; 'simple' = 'simple download, no sharing'
    '100' = 'bypassed: BITS downloads instead'; 'bypass' = 'bypassed: BITS downloads instead'
}
$mode = $null
$modeFrom = ''
$doPolicy = Get-KeyValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
$doMdm = Get-KeyValue 'HKLM:\SOFTWARE\Microsoft\PolicyManager\current\device\DeliveryOptimization'
if ($doPolicy.ContainsKey('DODownloadMode')) {
    $mode = "$($doPolicy['DODownloadMode'])"
    $modeFrom = 'Group Policy'
} elseif ($doMdm.ContainsKey('DODownloadMode')) {
    $mode = "$($doMdm['DODownloadMode'])"
    $modeFrom = 'device management'
} elseif (Get-Command -Name Get-DeliveryOptimizationPerfSnap -ErrorAction SilentlyContinue) {
    # Not set by policy: ask the service which mode it works in.
    try {
        $mode = "$((Get-DeliveryOptimizationPerfSnap -WarningAction SilentlyContinue).DownloadMode)"
        $modeFrom = 'in use; no policy sets it'
    } catch {
        $mode = $null
    }
}
Write-Output '== Delivery Optimization =='
if ($mode) {
    $meaning = if ($modes.ContainsKey($mode.ToLowerInvariant())) { $modes[$mode.ToLowerInvariant()] } else { 'mode not known to this script' }
    Write-Pair 'Download mode' ('{0}: {1} ({2})' -f (ConvertTo-Ascii $mode), $meaning, $modeFrom)
} else {
    Write-Pair 'Download mode' 'not set by policy, and the service could not be asked'
}
Write-Output ''

$summary = @($(if ($source -like 'not known*') { 'the source of updates is {0}' -f $source } else { 'updates come from {0}' -f $source }))
$summary += if ($rows.Count -gt 0) { 'values set by policy: {0}' -f $rows.Count } else { 'no update policy is set' }
$summary += if ($paused.Count -gt 0) { 'PAUSED: {0}' -f ($paused -join '; ') } else { 'updates are not paused' }
if ($policyAu['NoAutoUpdate'] -eq 1) { $summary += 'automatic updates are switched off' }
Write-Output ('Result: {0}.' -f ($summary -join '; '))
exit 0
