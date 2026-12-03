<#
.SYNOPSIS
Lists the software that was installed, updated or removed in the last days.

.DESCRIPTION
EasyRMM built-in script win.software.recently-changed. Read-only.
Two sources: what Windows Installer wrote to the Application event log (installations, updates and removals of MSI
packages, with who ran them), and the installed programs whose recorded install date is in the period.
Exit code 0 always, unless neither source can be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'
$maxRows = 300

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Text {
    param($Key, [string]$ValueName)
    $value = $Key.GetValue($ValueName, $null)
    if ($null -eq $value) { return '' }
    (("$value") -replace '[\x00-\x1f]', ' ').Trim()
}

function Get-AccountName {
    param([string]$Sid)
    if ($Sid -eq '') { return '-' }
    try {
        (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

function Get-ProgramsBelow {
    param([string]$Hive, [string]$View, [string]$SubKey, [string]$For)
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]$Hive, [Microsoft.Win32.RegistryView]$View)
    try {
        $uninstall = $root.OpenSubKey($SubKey)
        if ($null -eq $uninstall) { return }
        try {
            foreach ($id in $uninstall.GetSubKeyNames()) {
                $key = $null
                try { $key = $uninstall.OpenSubKey($id) } catch { $key = $null }
                if ($null -eq $key) { continue }
                try {
                    $display = Get-Text $key 'DisplayName'
                    if ($display -eq '') { continue }
                    # The same programs that "Installed software" lists: no parts of Windows or of other programs, no updates.
                    if ((Get-Text $key 'SystemComponent') -eq '1') { continue }
                    if ((Get-Text $key 'ParentKeyName') -ne '' -or (Get-Text $key 'ParentDisplayName') -ne '') { continue }
                    if (@('Update', 'Hotfix', 'Security Update') -contains (Get-Text $key 'ReleaseType')) { continue }
                    if ((Get-Text $key 'WindowsInstaller') -ne '1' -and (Get-Text $key 'UninstallString') -eq '') { continue }
                    # Installers record the day as yyyyMMdd. Anything else is not a date to trust.
                    $day = [datetime]::MinValue
                    $dated = [datetime]::TryParseExact((Get-Text $key 'InstallDate'), 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$day)
                    $version = Get-Text $key 'DisplayVersion'
                    $publisher = Get-Text $key 'Publisher'
                    [pscustomobject]@{
                        Dated     = $dated
                        Day       = $day
                        Installed = if ($dated) { $day.ToString('yyyy-MM-dd') } else { '-' }
                        Name      = $display
                        Version   = if ($version -ne '') { $version } else { '-' }
                        Publisher = if ($publisher -ne '') { $publisher } else { '-' }
                        For       = $For
                    }
                } finally {
                    $key.Close()
                }
            }
        } finally {
            $uninstall.Close()
        }
    } finally {
        $root.Close()
    }
}

$since = (Get-Date).AddDays(-$Days)
$sinceText = $since.ToString('yyyy-MM-dd HH:mm')
Write-Output ('Period: since {0} (days back: {1}).' -f $sinceText, $Days)
Write-Output ''

# --- What Windows Installer logged. The event IDs say what happened; the texts are in the computer's language.
#     1033: a product was installed. 1034: removed. 1036: an update of a product was installed.
#     In each, the values are: product name, version, language, the status (0 is success) and the manufacturer.
Write-Output '== Windows Installer: installed, updated and removed =='
$kinds = @{ 1033 = 'installed'; 1034 = 'removed'; 1036 = 'update installed' }
$events = $null
$eventsError = ''
try {
    $filter = @{ LogName = 'Application'; ProviderName = 'MsiInstaller'; Id = 1033, 1034, 1036; StartTime = $since }
    $events = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 2000 -ErrorAction Stop)
} catch {
    # Nothing found comes back as an error too.
    if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { $events = @() } else { $eventsError = $_.Exception.Message }
}
$changes = @()
if ($null -eq $events) {
    Write-Output ('The Application event log could not be read: {0}' -f $eventsError)
} else {
    $changes = @($events | Sort-Object -Property TimeCreated -Descending | ForEach-Object {
            $values = @($_.Properties | ForEach-Object { "$($_.Value)" })
            $status = if ($values.Count -gt 3) { $values[3] } else { '' }
            $what = $kinds[[int]$_.Id]
            if ($status -ne '' -and $status -ne '0') { $what = '{0}: FAILED (status {1})' -f $what, $status }
            [pscustomobject]@{
                When    = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm')
                What    = $what
                Product = if ($values.Count -gt 0 -and $values[0] -ne '') { $values[0] } else { '-' }
                Version = if ($values.Count -gt 1 -and $values[1] -ne '') { $values[1] } else { '-' }
                By      = Get-AccountName "$($_.UserId)"
            }
        })
    if ($changes.Count -eq 0) {
        Write-Output 'None.'
    } else {
        Write-Table ($changes | Select-Object -First $maxRows)
        if ($changes.Count -gt $maxRows) { Write-Output ('... and {0} older ones, not shown.' -f ($changes.Count - $maxRows)) }
    }
    # A log that does not reach back to the start of the period cannot show all of it.
    $oldest = @(Get-WinEvent -LogName Application -Oldest -MaxEvents 1 -ErrorAction SilentlyContinue)
    if ($oldest.Count -gt 0 -and $oldest[0].TimeCreated -gt $since) {
        Write-Output ('The Application event log only reaches back to {0}: older changes are not in it.' -f $oldest[0].TimeCreated.ToString('yyyy-MM-dd HH:mm'))
    }
}
Write-Output ''

# --- Installed programs with an install date in the period: this also shows what was not installed by Windows Installer.
$uninstallKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
$uninstallKey32 = 'SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
$programs = @()
if ([Environment]::Is64BitOperatingSystem) {
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Registry64' $uninstallKey 'machine')
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Registry32' $uninstallKey 'machine')
} else {
    $programs += @(Get-ProgramsBelow 'LocalMachine' 'Default' $uninstallKey 'machine')
}
$users = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Default)
$loaded = @($users.GetSubKeyNames() | Where-Object { $_ -match '^S-1-\d+(-\d+)+$' })
$users.Close()
foreach ($sid in $loaded) {
    $account = Get-AccountName $sid
    $programs += @(Get-ProgramsBelow 'Users' 'Default' ($sid + '\' + $uninstallKey) $account)
    $programs += @(Get-ProgramsBelow 'Users' 'Default' ($sid + '\' + $uninstallKey32) $account)
}
$recent = @($programs | Where-Object { $_.Dated -and $_.Day -ge $since.Date } | Sort-Object -Property @{ Expression = 'Day'; Descending = $true }, Name)
$undated = @($programs | Where-Object { -not $_.Dated }).Count

Write-Output '== Installed programs with an install date in the period =='
if ($recent.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($recent | Select-Object -First $maxRows -Property Installed, Name, Version, Publisher, For)
    if ($recent.Count -gt $maxRows) { Write-Output ('... and {0} more, not shown.' -f ($recent.Count - $maxRows)) }
}
Write-Output ('The date is the day of the last installation or upgrade. Programs that record no date, and so cannot be placed: {0} of {1}.' -f $undated, $programs.Count)
Write-Output ''

if ($null -eq $events) {
    Write-Output ('Result: since {0}: programs with an install date in the period: {1}; the Windows Installer events could not be read.' -f $sinceText, $recent.Count)
    exit 0
}
$installed = @($changes | Where-Object { $_.What -eq 'installed' }).Count
$removed = @($changes | Where-Object { $_.What -eq 'removed' }).Count
$updated = @($changes | Where-Object { $_.What -eq 'update installed' }).Count
$failed = @($changes | Where-Object { $_.What -like '*FAILED*' }).Count
Write-Output ('Result: since {0}: Windows Installer installed {1}, removed {2}, installed updates {3}, failed {4}; programs with an install date in the period: {5}.' -f
    $sinceText, $installed, $removed, $updated, $failed, $recent.Count)
exit 0
