<#
.SYNOPSIS
Lists the Store apps installed for any user of this computer, and the apps that new users get.

.DESCRIPTION
EasyRMM built-in script win.software.store-apps. Read-only.
Frameworks, and the apps that are part of Windows itself, are counted and not listed.
Exit code 0 always, unless Windows cannot be asked for its apps at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(0, 100)]
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'
$maxRows = 500

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim() -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Capped {
    param($Rows)
    Write-Table ($Rows | Select-Object -First $maxRows)
    if ($Rows.Count -gt $maxRows) { Write-Output ('... and {0} more, not shown.' -f ($Rows.Count - $maxRows)) }
}

function Test-NameMatch {
    param([string]$Text)
    $Name -eq '' -or $Text.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Get-PublisherName {
    param($Package)
    # The signer's common name; a Store publisher that is not Microsoft signs with an ID, and its name is in the manifest.
    $publisher = "$($Package.Publisher)"
    $common = $publisher
    if ($publisher -match 'CN="([^"]+)"') { $common = $Matches[1] } elseif ($publisher -match 'CN=([^,]+)') { $common = $Matches[1].Trim() }
    if ($common -match '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$' -and $Package.InstallLocation) {
        try {
            $manifest = Join-Path $Package.InstallLocation 'AppxManifest.xml'
            $display = "$(([xml](Get-Content -LiteralPath $manifest -Raw -ErrorAction Stop)).Package.Properties.PublisherDisplayName)".Trim()
            if ($display -ne '' -and $display -notmatch '^ms-resource:') { $common = $display }
        } catch {
            Write-Verbose ('The manifest of {0} could not be read: {1}' -f $Package.Name, $_.Exception.Message)
        }
    }
    if ($common -eq '') { return '-' }
    $common -replace '[^\x20-\x7e]', '?'
}

if (-not (Get-Command -Name Get-AppxPackage -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: this edition of Windows has no Store apps to list (its Appx commands are missing).'
    exit 0
}

$all = @(Get-AppxPackage -AllUsers)
$frameworks = @($all | Where-Object { $_.IsFramework -or $_.IsResourcePackage -or $_.IsBundle }).Count
$candidates = @($all | Where-Object { -not ($_.IsFramework -or $_.IsResourcePackage -or $_.IsBundle) })
$system = @($candidates | Where-Object { "$($_.SignatureKind)" -eq 'System' }).Count

$installed = @($candidates | Where-Object { "$($_.SignatureKind)" -ne 'System' } | ForEach-Object {
        # The users who have it installed; the SYSTEM account only holds a copy ready for them.
        $users = @($_.PackageUserInformation | Where-Object {
                "$($_.InstallState)" -eq 'Installed' -and "$($_.UserSecurityId.Sid)" -notmatch '^S-1-5-(18|19|20)$'
            }).Count
        if ($users -gt 0) {
            [pscustomobject]@{
                Name         = $_.Name
                Version      = "$($_.Version)"
                Architecture = "$($_.Architecture)".ToLowerInvariant()
                Publisher    = Get-PublisherName $_
                Users        = $users
            }
        }
    } | Where-Object { Test-NameMatch $_.Name } | Sort-Object -Property Name, Version, Architecture)

$title = if ($Name -ne '') { ' with "{0}" in the name' -f $Name } else { '' }
Write-Output ('== Store apps installed for at least one user{0} ==' -f $title)
if ($installed.Count -eq 0) { Write-Output 'None.' } else { Write-Capped $installed }
Write-Output ''
Write-Output ('Not listed: {0} apps that are part of Windows itself, and {1} frameworks and resource packages.' -f $system, $frameworks)
Write-Output ''

Write-Output ('== Apps that new users get{0} ==' -f $title)
$provisioned = $null
$provisionedError = ''
if (Get-Command -Name Get-AppxProvisionedPackage -ErrorAction SilentlyContinue) {
    try {
        $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { Test-NameMatch "$($_.DisplayName)" } | ForEach-Object {
                [pscustomobject]@{ Name = "$($_.DisplayName)"; Version = "$($_.Version)" }
            } | Sort-Object -Property Name, Version)
    } catch {
        $provisionedError = $_.Exception.Message
    }
} else {
    $provisionedError = 'this edition of Windows has no command for it'
}
if ($null -eq $provisioned) {
    Write-Output ('Could not be read: {0}' -f $provisionedError)
} elseif ($provisioned.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Capped $provisioned
    Write-Output ''
    Write-Output 'A provisioned app is a bundle, so its version can differ from the version a user has installed.'
}
Write-Output ''

$forNew = if ($null -eq $provisioned) { 'the apps for new users could not be read' } else { 'provisioned for new users: {0}' -f $provisioned.Count }
$scope = if ($Name -ne '') { 'with "{0}" in the name: ' -f $Name } else { '' }
Write-Output ('Result: {0}Store apps installed for at least one user: {1}; {2}.' -f $scope, $installed.Count, $forNew)
exit 0
