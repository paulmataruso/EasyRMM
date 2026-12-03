<#
.SYNOPSIS
Asks Microsoft 365 Apps (Office Click-to-Run) to look for an update now and install it in the background.

.DESCRIPTION
EasyRMM built-in script win.software.office-update. Changes the computer: Click-to-Run downloads and installs the
newest version of its update channel, silently. Open Office programs are left open, and the update is finished when
they are closed, unless -CloseApps is given: then they are closed, and unsaved work in them can be lost.
With -WhatIf it only says what it would ask for.
Exit code 0: the update was asked for (or would be), or this computer has no Click-to-Run Office.
Exit code 1: updates are turned off for Office here, or Click-to-Run did not take the request.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$CloseApps
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-16} {1}' -f ($Name + ':'), $Value)
}

function Get-Text {
    param($Key, [string]$ValueName)
    $value = $Key.GetValue($ValueName, $null)
    if ($null -eq $value) { return '' }
    (("$value") -replace '[\x00-\x1f]', ' ').Trim()
}

function Open-Key {
    # A key of the machine's registry on its own side (64-bit on 64-bit Windows); $null when it is not there.
    param([string]$Path)
    $view = if ([Environment]::Is64BitOperatingSystem) { [Microsoft.Win32.RegistryView]::Registry64 } else { [Microsoft.Win32.RegistryView]::Default }
    $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
    try {
        try { return $root.OpenSubKey($Path) } catch { return $null }
    } finally {
        $root.Close()
    }
}

$configuration = Open-Key 'SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
$releaseIds = if ($null -ne $configuration) { Get-Text $configuration 'ProductReleaseIds' } else { '' }
if ($releaseIds -eq '') {
    if ($null -ne $configuration) { $configuration.Close() }
    Write-Output 'Result: does not apply: this computer has no Microsoft 365 Apps or Office installed by Click-to-Run.'
    exit 0
}
$version = Get-Text $configuration 'VersionToReport'
$updatesEnabled = Get-Text $configuration 'UpdatesEnabled'
$configuration.Close()

$policyUpdates = ''
$policy = Open-Key 'SOFTWARE\Policies\Microsoft\office\16.0\common\officeupdate'
if ($null -ne $policy) {
    $policyUpdates = Get-Text $policy 'enableautomaticupdates'
    $policy.Close()
}

Write-Pair 'Products' $releaseIds
Write-Pair 'Version now' $(if ($version -ne '') { $version } else { 'not recorded' })

# Where updates are turned off, Click-to-Run takes the request and then does nothing: say so instead.
if ($policyUpdates -eq '0') {
    Write-Output 'Result: nothing was asked for: a policy turns updates off for Office on this computer.'
    exit 1
}
if ($updatesEnabled -eq 'False' -and $policyUpdates -ne '1') {
    Write-Output 'Result: nothing was asked for: updates are turned off in the Office configuration of this computer.'
    exit 1
}

$common = if ($env:CommonProgramW6432) { $env:CommonProgramW6432 } else { $env:CommonProgramFiles }
$client = Join-Path $common 'Microsoft Shared\ClickToRun\OfficeC2RClient.exe'
if (-not (Test-Path -LiteralPath $client -PathType Leaf)) {
    Write-Output ('Result: nothing was asked for: the Click-to-Run client is missing ({0}); Office may need a repair.' -f $client)
    exit 1
}

$close = if ($CloseApps) { 'true' } else { 'false' }
$arguments = @('/update', 'user', 'updatepromptuser=false', ('forceappshutdown=' + $close), 'displaylevel=false')
$how = if ($CloseApps) { 'open Office programs are closed for it, and unsaved work in them can be lost' } else { 'open Office programs stay open, and the update is finished when they are closed' }
Write-Pair 'Request' ('OfficeC2RClient.exe {0}' -f ($arguments -join ' '))
Write-Output ''

if (-not $PSCmdlet.ShouldProcess('Microsoft 365 Apps (Click-to-Run)', 'ask for an update now')) {
    Write-Output ('Result: nothing was changed (dry run): Office would be asked to update now; {0}.' -f $how)
    exit 0
}

try {
    $process = Start-Process -FilePath $client -ArgumentList $arguments -PassThru -WindowStyle Hidden
} catch {
    Write-Output ('Result: the update was not asked for: the Click-to-Run client could not be started: {0}' -f $_.Exception.Message)
    exit 1
}
# Read the handle now: without it the exit code of a process that has ended is not kept.
$null = $process.Handle
# The client hands the request to the Click-to-Run service and ends; the service does the work afterwards.
if (-not $process.WaitForExit(120000)) {
    Write-Output ('Result: Office was asked to update now, and its client is still working after two minutes; {0}. Look at the version again later.' -f $how)
    exit 0
}
if ($process.ExitCode -ne 0) {
    Write-Output ('Result: the update was not asked for: the Click-to-Run client ended with exit code {0}.' -f $process.ExitCode)
    exit 1
}
Write-Output ('Result: Office (version {0}) was asked to update now; it downloads and installs in the background, and {1}. Look at the version again later: this script does not wait for it.' -f $version, $how)
exit 0
