<#
.SYNOPSIS
Shows whether Windows is licensed: edition, licence channel, status, the end of the product key and the time left.

.DESCRIPTION
EasyRMM built-in script win.system.activation-check. Read-only.
Of the product key it shows the last five characters, which is what Windows itself shows; it never reads the key.
Exit code 0: Windows is licensed. Exit code 1: it is not: not activated, in a grace period, or without a product key.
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
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

$statuses = @{
    0 = 'not licensed'
    1 = 'licensed'
    2 = 'not activated yet (first grace period)'
    3 = 'not activated (grace period after a change of hardware)'
    4 = 'not genuine (grace period)'
    5 = 'not activated (Windows shows notifications)'
    6 = 'not activated (extended grace period)'
}

function Get-StatusText {
    param($Product)
    $code = [int]$Product.LicenseStatus
    if ($statuses.ContainsKey($code)) { $statuses[$code] } else { 'status {0}' -f $code }
}

# Windows' own licences are those of this application; only one with a product key installed can be in use.
# The properties are named one by one: the licensing service is slow to work out the others.
$application = '55c92734-d682-4d71-983e-d6ec3f16059f'
$wanted = 'Name, Description, LicenseStatus, PartialProductKey, GracePeriodRemaining, ProductKeyChannel, LicenseIsAddon, KeyManagementServiceMachine, DiscoveredKeyManagementServiceMachineName'
$products = @(Get-CimInstance -Query "SELECT $wanted FROM SoftwareLicensingProduct WHERE ApplicationID = '$application' AND PartialProductKey IS NOT NULL")
$edition = ConvertTo-Ascii (Get-CimInstance -ClassName Win32_OperatingSystem).Caption

$main = @($products | Where-Object { -not $_.LicenseIsAddon })
if ($main.Count -eq 0) {
    Write-Pair 'Edition' $edition
    Write-Pair 'Product key' 'none installed'
    Write-Output ''
    Write-Output 'Result: Windows is not licensed: no product key is installed.'
    exit 1
}
# Should Windows hold more than one key, the licensed one is the one in use.
$product = @($main | Sort-Object -Property @{ Expression = { $_.LicenseStatus -eq 1 }; Descending = $true })[0]

$channelCode = "$($product.ProductKeyChannel)"
$channel = switch -Regex ($channelCode) {
    '^Retail:TB:Eval' { 'evaluation, limited in time'; break }
    '^Retail' { 'retail'; break }
    '^OEM' { 'OEM, it came with the computer'; break }
    '^Volume:GVLK' { 'volume, activated by a KMS server or by Active Directory'; break }
    '^Volume:MAK' { 'volume, multiple activation key (MAK)'; break }
    '^Volume:CSVLK' { 'volume, key of a KMS server'; break }
    '^Volume' { 'volume'; break }
    default { 'not known' }
}
if ($channelCode) { $channel += ' [{0}]' -f (ConvertTo-Ascii $channelCode) }

$status = Get-StatusText $product
$licensed = [int]$product.LicenseStatus -eq 1
$minutes = [double]$product.GracePeriodRemaining
if ($minutes -gt 0) {
    $days = [math]::Floor($minutes / 1440)
    $left = '{0} days, until {1}' -f $days, (Get-Date).AddMinutes($minutes).ToString('yyyy-MM-dd')
} elseif ($licensed) {
    $left = 'no limit'
} else {
    $left = 'none'
}

Write-Output '== Windows licence =='
Write-Pair 'Edition' $edition
Write-Pair 'Licence' (ConvertTo-Ascii $product.Name)
Write-Pair 'Channel' $channel
Write-Pair 'Status' $status
Write-Pair 'Product key' ('ends in {0}' -f $product.PartialProductKey)
Write-Pair 'Time left' $left
if ($channelCode -like 'Volume:GVLK*') {
    $server = if ($product.KeyManagementServiceMachine) { '{0} (set on this computer)' -f $product.KeyManagementServiceMachine }
    elseif ($product.DiscoveredKeyManagementServiceMachineName) { '{0} (found through DNS)' -f $product.DiscoveredKeyManagementServiceMachineName }
    else { 'none set and none found through DNS' }
    Write-Pair 'KMS server' (ConvertTo-Ascii $server)
}
Write-Output ''

$addons = @($products | Where-Object { $_.LicenseIsAddon })
if ($addons.Count -gt 0) {
    Write-Output '== Additional licences =='
    Write-Table ($addons | ForEach-Object {
            [pscustomobject]@{ Licence = ConvertTo-Ascii $_.Name; Status = Get-StatusText $_; 'Key ends in' = $_.PartialProductKey }
        })
    Write-Output ''
}

if (-not $licensed) {
    Write-Output ('Result: {0} is not licensed: {1}.' -f $edition, $status)
    exit 1
}
$limit = if ($minutes -gt 0) { ', with {0} days left' -f $days } else { '' }
Write-Output ('Result: {0} is licensed{1}.' -f $edition, $limit)
exit 0
