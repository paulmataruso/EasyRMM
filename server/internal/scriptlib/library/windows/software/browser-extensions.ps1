<#
.SYNOPSIS
Lists the browser extensions of every user: Chrome and Edge extensions, Firefox add-ons, and extensions forced by policy.

.DESCRIPTION
EasyRMM built-in script win.software.browser-extensions. Read-only.
It reads the extension folders and add-on lists in every Windows profile on this computer, for every browser profile
in them, and the policies that force extensions in. It reads no browsing data and starts no browser.
Exit code 0 always, unless the list of Windows profiles cannot be read.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$maxRows = 1000

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# The parser that Windows PowerShell's own JSON command uses, used directly: it keeps names that differ only in
# capitals apart, which an extension's files may have.
Add-Type -AssemblyName System.Web.Extensions
$script:Json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$script:Json.MaxJsonLength = 32MB

function Read-Json {
    # The file as dictionaries and lists; $null when it is not there, is larger than 16 MB or is not JSON.
    param([string]$Path)
    try {
        $file = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($file.Length -gt 16MB) { return $null }
        return $script:Json.DeserializeObject([IO.File]::ReadAllText($file.FullName))
    } catch {
        return $null
    }
}

function Get-Field {
    param($Dictionary, [string]$Name)
    # The parser makes a Dictionary of names and values of every JSON object.
    if ($Dictionary -is [System.Collections.Generic.Dictionary[string, object]] -and $Dictionary.ContainsKey($Name) -and $null -ne $Dictionary[$Name]) {
        return $Dictionary[$Name]
    }
    $null
}

function Format-Text {
    param($Value, [int]$Most = 70)
    $text = ("$Value" -replace '[\x00-\x1f]', ' ').Trim()
    if ($text.Length -gt $Most) { $text = $text.Substring(0, $Most - 3) + '...' }
    $text
}

function Get-AccountName {
    param([string]$Sid)
    try {
        (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        $Sid
    }
}

function Get-ExtensionName {
    # An extension names itself in its manifest, or points with __MSG_key__ at the texts of its default language.
    param($Manifest, [string]$Folder)
    $name = "$(Get-Field $Manifest 'name')"
    if ($name -notmatch '^__MSG_(.+)__$') { return $name }
    $key = $Matches[1]
    $locales = @("$(Get-Field $Manifest 'default_locale')", 'en', 'en_US', 'en_GB') | Where-Object { $_ -match '^[A-Za-z0-9_-]{1,20}$' } | Select-Object -Unique
    foreach ($locale in $locales) {
        $messages = Read-Json (Join-Path (Join-Path (Join-Path $Folder '_locales') $locale) 'messages.json')
        if ($messages -isnot [System.Collections.IDictionary]) { continue }
        foreach ($entry in @($messages.Keys)) {
            if ($entry -ne $key) { continue }
            $message = "$(Get-Field $messages[$entry] 'message')"
            if ($message -ne '') { return $message }
        }
    }
    $name
}

function Get-ChromiumExtension {
    # The extensions in the profiles of a browser built on Chromium: User Data\<profile>\Extensions\<id>\<version>\manifest.json.
    param([string]$User, [string]$Browser, [string]$UserData)
    $profiles = @(Get-ChildItem -LiteralPath $UserData -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Extensions') -PathType Container } | Select-Object -First 50)
    foreach ($browserProfile in $profiles) {
        $script:ProfilesSeen++
        $ids = @(Get-ChildItem -LiteralPath (Join-Path $browserProfile.FullName 'Extensions') -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match '^[a-p]{32}$' })
        foreach ($id in $ids) {
            # A folder per version that is on the disk: the highest is the one in use.
            $versions = @(Get-ChildItem -LiteralPath $id.FullName -Directory -Force -ErrorAction SilentlyContinue | Sort-Object -Property @{
                    Expression = { if ($_.Name -match '^\d+(\.\d+){1,3}') { [version]$Matches[0] } else { [version]'0.0' } }
                }, Name)
            if ($versions.Count -eq 0) { continue }
            $folder = $versions[-1].FullName
            $manifest = Read-Json (Join-Path $folder 'manifest.json')
            if ($manifest -is [System.Collections.IDictionary]) {
                $name = Get-ExtensionName $manifest $folder
                $version = "$(Get-Field $manifest 'version')"
            } else {
                $name = '(its manifest could not be read)'
                $version = $versions[-1].Name -replace '_\d+$', ''
            }
            [pscustomobject]@{
                User      = $User
                Browser   = $Browser
                Profile   = $browserProfile.Name
                Extension = Format-Text $name
                Version   = Format-Text $version 30
                Id        = $id.Name
            }
        }
    }
}

function Get-FirefoxAddon {
    # Firefox keeps a profile's add-ons in its extensions.json.
    param([string]$User, [string]$Profiles)
    foreach ($browserProfile in @(Get-ChildItem -LiteralPath $Profiles -Directory -Force -ErrorAction SilentlyContinue | Select-Object -First 50)) {
        $list = Join-Path $browserProfile.FullName 'extensions.json'
        if (-not (Test-Path -LiteralPath $list -PathType Leaf)) { continue }
        $script:ProfilesSeen++
        $data = Read-Json $list
        $addons = @(Get-Field $data 'addons')
        if ($null -eq (Get-Field $data 'addons')) {
            [pscustomobject]@{ User = $User; Browser = 'Firefox'; Profile = $browserProfile.Name; Extension = '(its add-on list could not be read)'; Version = '-'; Id = '-' }
            continue
        }
        foreach ($addon in $addons) {
            # Extensions that somebody or something added: not themes and dictionaries, and not what Firefox is built with.
            if ("$(Get-Field $addon 'type')" -ne 'extension') { continue }
            if ("$(Get-Field $addon 'location')" -match '^app-(builtin|builtin-addons|system-defaults|system-addons)$') { continue }
            $name = "$(Get-Field (Get-Field $addon 'defaultLocale') 'name')"
            $state = if ((Get-Field $addon 'active') -eq $false) { ' (turned off)' } else { '' }
            [pscustomobject]@{
                User      = $User
                Browser   = 'Firefox'
                Profile   = $browserProfile.Name
                Extension = (Format-Text $name) + $state
                Version   = Format-Text (Get-Field $addon 'version') 30
                Id        = Format-Text (Get-Field $addon 'id') 60
            }
        }
    }
}

# Every Windows profile of a person: local, domain and Entra ID accounts.
$script:ProfilesSeen = 0
$windowsProfiles = @()
$profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
foreach ($key in @(Get-ChildItem -Path $profileList -ErrorAction Stop)) {
    $sid = $key.PSChildName
    if ($sid -notmatch '^S-1-(5-21|12-1)-\d+(-\d+)+$') { continue }
    $path = "$($key.GetValue('ProfileImagePath'))"
    if ($path -eq '' -or -not (Test-Path -LiteralPath $path -PathType Container)) { continue }
    $windowsProfiles += [pscustomobject]@{ Sid = $sid; Path = $path; User = Get-AccountName $sid }
}

$extensions = @()
foreach ($windowsProfile in $windowsProfiles) {
    $local = Join-Path $windowsProfile.Path 'AppData\Local'
    $roaming = Join-Path $windowsProfile.Path 'AppData\Roaming'
    $extensions += @(Get-ChromiumExtension $windowsProfile.User 'Chrome' (Join-Path $local 'Google\Chrome\User Data'))
    $extensions += @(Get-ChromiumExtension $windowsProfile.User 'Edge' (Join-Path $local 'Microsoft\Edge\User Data'))
    $extensions += @(Get-FirefoxAddon $windowsProfile.User (Join-Path $roaming 'Mozilla\Firefox\Profiles'))
}
$extensions = @($extensions | Sort-Object -Property User, Browser, Profile, Extension, Id)

Write-Output '== Extensions in the browser profiles of every user =='
if ($extensions.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($extensions | Select-Object -First $maxRows)
    if ($extensions.Count -gt $maxRows) { Write-Output ('... and {0} more, not shown.' -f ($extensions.Count - $maxRows)) }
    Write-Output ''
    Write-Output 'Chrome and Edge keep a few extensions of their own in every profile; they are listed like the others.'
}
Write-Output ''

# Extensions that a policy installs, for the machine and for each user whose registry is loaded.
$policies = @(
    @{ Browser = 'Chrome'; Path = 'SOFTWARE\Policies\Google\Chrome'; List = 'ExtensionInstallForcelist' },
    @{ Browser = 'Edge'; Path = 'SOFTWARE\Policies\Microsoft\Edge'; List = 'ExtensionInstallForcelist' },
    @{ Browser = 'Firefox'; Path = 'SOFTWARE\Policies\Mozilla\Firefox'; List = 'Extensions\Install' }
)
$scopes = @(@{ Root = 'HKLM:\'; For = 'the machine' })
foreach ($hive in @(Get-ChildItem -Path 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-(5-21|12-1)-\d+(-\d+)+$' })) {
    $scopes += @{ Root = 'Registry::HKEY_USERS\' + $hive.PSChildName + '\'; For = Get-AccountName $hive.PSChildName }
}
$forced = @()
$otherPolicies = @()
foreach ($scope in $scopes) {
    foreach ($policy in $policies) {
        $base = $scope.Root + $policy.Path
        $list = Get-Item -LiteralPath ($base + '\' + $policy.List) -ErrorAction SilentlyContinue
        if ($null -ne $list) {
            foreach ($valueName in @($list.GetValueNames())) {
                $forced += [pscustomobject]@{ Browser = $policy.Browser; 'Applies to' = $scope.For; 'Extension (ID and where it comes from)' = Format-Text $list.GetValue($valueName) 150 }
            }
        }
        # ExtensionSettings is the other policy that can install extensions; it is a document of its own.
        $settings = Get-Item -LiteralPath $base -ErrorAction SilentlyContinue
        $hasSettings = ($null -ne $settings -and @($settings.GetValueNames()) -contains 'ExtensionSettings') -or (Test-Path -LiteralPath ($base + '\ExtensionSettings'))
        if ($hasSettings) { $otherPolicies += '{0} for {1}' -f $policy.Browser, $scope.For }
    }
}
Write-Output '== Extensions forced by policy =='
if ($forced.Count -eq 0) { Write-Output 'None.' } else { Write-Table ($forced | Sort-Object -Property Browser, 'Applies to') }
if ($otherPolicies.Count -gt 0) {
    Write-Output ''
    Write-Output ('An ExtensionSettings policy is also set, which this script does not read: {0}.' -f ($otherPolicies -join '; '))
}
Write-Output ''

if ($extensions.Count -eq 0 -and $forced.Count -eq 0) {
    Write-Output ('Result: no browser extension was found (Windows profiles looked at: {0}; browser profiles in them: {1}).' -f $windowsProfiles.Count, $script:ProfilesSeen)
    exit 0
}
$owners = @($extensions | ForEach-Object { $_.User } | Sort-Object -Unique).Count
$browserProfiles = @($extensions | ForEach-Object { '{0}|{1}|{2}' -f $_.User, $_.Browser, $_.Profile } | Sort-Object -Unique).Count
Write-Output ('Result: extensions found: {0}, in browser profiles: {1}, of users: {2} (Windows profiles looked at: {3}); forced by policy: {4}.' -f
    @($extensions | Where-Object { $_.Id -ne '-' }).Count, $browserProfiles, $owners, $windowsProfiles.Count, $forced.Count)
exit 0
