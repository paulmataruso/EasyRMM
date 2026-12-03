<#
.SYNOPSIS
Makes the computer read its Group Policy again now and reapply all of it, instead of waiting for the next refresh.

.DESCRIPTION
EasyRMM built-in script win.domain.refresh-group-policy. Changes the computer: its Group Policy is processed again and
every setting in it reapplied (gpupdate /target:computer /force). No user is signed out and nothing is restarted.
Exit code 0: the policy was processed. Exit code 1: gpupdate failed, or the processing failed or did not end in time.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-12} {1}' -f ($Name + ':'), $Value)
}

function Get-ExtensionName {
    param([string]$Id)
    $name = ''
    $key = Get-Item -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\GPExtensions\' + $Id) -ErrorAction SilentlyContinue
    if ($key) { $name = [string]$key.GetValue('') }
    if (-not $name -and $Id -eq '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}') { $name = 'Registry (administrative templates)' }
    if (-not $name) { $name = $Id }
    $name
}

function Get-ErrorText {
    param([long]$Code)
    # Small numbers are Windows error codes; large ones are written as Windows writes them, in hexadecimal.
    $shown = "$Code"
    $signed = $Code
    if ($Code -gt 65535) { $shown = '0x{0:X8}' -f $Code }
    if ($Code -gt 2147483647) { $signed = $Code - 4294967296 }
    $text = ''
    try { $text = ([System.ComponentModel.Win32Exception][int]$signed).Message } catch { $text = '' }
    if ($text) { return ('error {0}: {1}' -f $shown, $text) }
    'error {0}' -f $shown
}

$tool = Join-Path $env:SystemRoot 'System32\gpupdate.exe'
if (-not (Test-Path -LiteralPath $tool)) {
    Write-Output 'Result: this Windows has no gpupdate.exe, so its Group Policy cannot be refreshed from here.'
    exit 1
}
$cs = Get-CimInstance -ClassName Win32_ComputerSystem
$log = 'Microsoft-Windows-GroupPolicy/Operational'
$started = (Get-Date).AddSeconds(-2)

# /force reapplies every setting, changed or not. Never /logoff, /boot or /sync, which sign users out or restart.
# Where a setting can only be applied at startup gpupdate asks whether to restart: the "N" it is handed says no.
Write-Output '== gpupdate /target:computer /force =='
$previous = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $lines = @('N' | & $tool '/target:computer' '/force' '/wait:300' 2>&1 | ForEach-Object { "$_" })
} finally {
    $ErrorActionPreference = $previous
}
$exit = $LASTEXITCODE
$lines | Where-Object { $_.Trim() } | ForEach-Object { Write-Output $_.Trim() }
Write-Pair 'Exit code' $exit
Write-Output ''

# What Windows itself recorded of the processing: the event that ends it. Its last digit is the occasion (4: on
# request), its thousands the outcome (8 success, 6 warnings, 7 error). It is written as the processing ends.
$ended = $null
for ($attempt = 0; $attempt -lt 8 -and -not $ended; $attempt++) {
    $found = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = 8000, 8002, 8004, 8006, 7000, 7002, 7004, 7006, 6000, 6002, 6004, 6006; StartTime = $started } -ErrorAction SilentlyContinue)
    $onRequest = @($found | Where-Object { $_.Id % 10 -eq 4 })
    if ($onRequest.Count -gt 0) {
        $ended = $onRequest[0]
    } elseif ($found.Count -gt 0) {
        $ended = $found[0]
    } else {
        Start-Sleep -Seconds 2
    }
}

Write-Output '== What the Group Policy log recorded =='
$outcome = 'none'
$code = 0
if ($ended) {
    $values = @{}
    foreach ($node in ([xml]$ended.ToXml()).GetElementsByTagName('Data')) {
        $name = $node.GetAttribute('Name')
        if ($name) { $values[$name] = $node.InnerText }
    }
    [void][long]::TryParse([string]$values['ErrorCode'], [ref]$code)
    $outcome = switch ([int][math]::Floor($ended.Id / 1000)) {
        8 { 'succeeded' }
        6 { 'succeeded with warnings' }
        default { 'failed' }
    }
    Write-Pair 'Ended' $ended.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
    if ($outcome -eq 'succeeded') {
        Write-Pair 'Outcome' ('succeeded (event {0})' -f $ended.Id)
    } else {
        Write-Pair 'Outcome' ('{0} ({1}, event {2})' -f $outcome, (Get-ErrorText $code), $ended.Id)
    }
    if ($values.ContainsKey('PolicyElaspedTimeInSeconds')) { Write-Pair 'Took' ('{0} seconds' -f $values['PolicyElaspedTimeInSeconds']) }
} else {
    Write-Output 'No event that ends a processing of the computer''s policy was recorded since gpupdate was started.'
}
Write-Output ''

# Kinds of policy that can only be applied at startup say so in the computer's Group Policy state (status 1274).
$waiting = @()
$extensionPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine\Extension-List'
if (Test-Path -LiteralPath $extensionPath) {
    $waiting = @(Get-ChildItem -LiteralPath $extensionPath | Where-Object { ([long]$_.GetValue('Status', 0) -band 4294967295) -eq 1274 } | ForEach-Object { Get-ExtensionName $_.PSChildName })
}
$restart = ''
if ($waiting.Count -gt 0) {
    Write-Output ('These kinds of policy apply their settings only when the computer starts: {0}.' -f ($waiting -join ', '))
    Write-Output ''
    $restart = '; a restart is needed for {0}' -f ($waiting -join ', ')
}
$scope = 'Group Policy'
if (-not $cs.PartOfDomain) { $scope = 'local Group Policy (it is not in a domain)' }

if ($exit -ne 0) {
    Write-Output ('Result: gpupdate failed with exit code {0}, so the computer''s {1} was not refreshed{2}.' -f $exit, $scope, $restart)
    exit 1
}
if ($outcome -eq 'failed') {
    Write-Output ('Result: the computer''s {0} was processed again but the processing failed ({1}){2}.' -f $scope, (Get-ErrorText $code), $restart)
    exit 1
}
if ($outcome -eq 'none') {
    $busy = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = 4000, 4002, 4004, 4006; StartTime = $started } -MaxEvents 1 -ErrorAction SilentlyContinue)
    if ($busy.Count -gt 0) {
        Write-Output ('Result: the refresh of the computer''s {0} was started but had not ended when gpupdate stopped waiting for it; its end will be in the log {1}{2}.' -f $scope, $log, $restart)
        exit 1
    }
    Write-Output ('Result: gpupdate reported that the computer''s {0} was refreshed, but the Group Policy log has no record of it to confirm that{1}.' -f $scope, $restart)
    exit 0
}
$how = ''
if ($outcome -ne 'succeeded') { $how = ', with warnings ({0})' -f (Get-ErrorText $code) }
Write-Output ('Result: the computer''s {0} was read again and all of it reapplied{1}; users'' policy was not refreshed{2}.' -f $scope, $how, $restart)
exit 0
