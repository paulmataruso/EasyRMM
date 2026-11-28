# Checks a built agent MSI (ADR-0056), as EasyPatch's build-installer.ps1 checks its own: the token never reaches a log,
# and the package is for the platform it is named for. Windows only.
#
#   check-msi.ps1 -Msi <file> -Platform x64|arm64
param([Parameter(Mandatory)][string]$Msi, [Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string]$Platform)
$ErrorActionPreference = 'Stop'

$installer = New-Object -ComObject WindowsInstaller.Installer
$db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Msi, 0))

function Get-MsiValue($query) {
    $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @($query))
    $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
    $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
    $value = $null
    if ($rec) { $value = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, @(1)) }
    $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
    return $value
}

$hidden = Get-MsiValue 'SELECT `Value` FROM `Property` WHERE `Property` = ''MsiHiddenProperties'''
if (-not $hidden -or (($hidden -split ';') -notcontains 'TOKEN')) {
    throw "MsiHiddenProperties is '$hidden' and does not list TOKEN: the token would be written to MSI logs."
}
$template = Get-MsiValue 'SELECT `Template` FROM `ActionText` WHERE `Action` = ''WriteIniValues'''
if (-not $template -or $template -match '\[5\]') {
    throw "The WriteIniValues progress template is '$template' and shows the value: the token would be written to MSI logs."
}
$summary = $db.GetType().InvokeMember('SummaryInformation', 'GetProperty', $null, $db, @(0))
$platform = $summary.GetType().InvokeMember('Property', 'GetProperty', $null, $summary, @(7))
$want = if ($Platform -eq 'arm64') { 'Arm64' } else { 'x64' }
if ($platform -notlike "$want;*") { throw "The package's platform is '$platform', not $want." }
Write-Host "checked $Msi ($Platform)"
