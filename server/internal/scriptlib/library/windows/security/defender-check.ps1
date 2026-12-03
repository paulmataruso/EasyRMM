<#
.SYNOPSIS
Shows the state of Microsoft Defender Antivirus and fails when it is the antivirus and does not protect.

.DESCRIPTION
EasyRMM built-in script win.security.defender-check. Read-only.
Exit code 0: Microsoft Defender protects, or another product is the antivirus, or Defender is not installed.
Exit code 1: Microsoft Defender is the antivirus and real-time protection is off or its definitions are too old,
or it does not run and no other antivirus is known.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 60)]
    [int]$MaxSignatureAgeDays = 3
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-26} {1}' -f ($Name + ':'), $Value)
}

function Format-OnOff {
    param($Value)
    if ($null -eq $Value) { 'not reported' } elseif ($Value) { 'on' } else { 'OFF' }
}

function Format-When {
    param($Date)
    if ($null -eq $Date -or $Date.Year -lt 1990) { return 'never' }
    '{0} ({1} days ago)' -f $Date.ToString('yyyy-MM-dd HH:mm'), [math]::Max(0, ((Get-Date) - $Date).Days)
}

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
$hasCmdlet = [bool](Get-Command -Name Get-MpComputerStatus -ErrorAction SilentlyContinue)
if ($null -eq $service -and -not $hasCmdlet) {
    Write-Output 'Result: Microsoft Defender is not installed on this computer; nothing was checked.'
    exit 0
}

$mp = $null
$mpError = ''
if ($hasCmdlet) {
    # It fails when Defender's service is stopped, as it is when another product is the antivirus.
    try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { $mpError = $_.Exception.Message }
}

# The other antivirus products that registered with the Security Center and are on. Windows Server has no Security
# Center, so there this stays empty.
$defenderGuid = '{D68DDC3A-831F-4FAE-9E44-DA132C1ACF46}'
$othersOn = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
        Where-Object { $_.instanceGuid -ne $defenderGuid -and ([uint32]$_.productState -band 0xF000) -eq 0x1000 } |
        ForEach-Object { $_.displayName } | Sort-Object -Unique)
$isServer = (Get-CimInstance -ClassName Win32_OperatingSystem).ProductType -ne 1
$serviceText = if ($null -eq $service) { 'not installed' } else { '{0} (start type: {1})' -f $service.State.ToLower(), $service.StartMode.ToLower() }
$mode = if ($null -ne $mp) { [string]$mp.AMRunningMode } else { '' }

Write-Output '== Microsoft Defender Antivirus =='
Write-Pair 'Service' $serviceText

if ($null -eq $mp -or $mode -eq 'Not running') {
    if ($mpError) { Write-Pair 'State' ('Defender does not answer: ' + $mpError) } else { Write-Pair 'State' 'not running' }
    Write-Output ''
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: Microsoft Defender is off because another product is the antivirus: {0}.' -f ($othersOn -join ', '))
        exit 0
    }
    $why = if ($isServer) { ' (Windows Server does not register other products, so one may be there unseen)' } else { '' }
    Write-Output ('Result: Microsoft Defender is not running and no other antivirus is known to Windows{0}.' -f $why)
    exit 1
}

$passive = $mode -match 'Passive|EDR'
# Defender gives the largest number there is as the age of definitions that were never updated.
$age = [int][math]::Min([double]$mp.AntivirusSignatureAge, 99999)
$neverUpdated = $null -eq $mp.AntivirusSignatureLastUpdated -or $age -ge 99999
Write-Pair 'Running mode' $(if ($mode) { $mode } else { 'not reported' })
if ($othersOn.Count -gt 0) { Write-Pair 'Other antivirus that is on' ($othersOn -join ', ') }
Write-Pair 'Antivirus' (Format-OnOff $mp.AntivirusEnabled)
Write-Pair 'Real-time protection' (Format-OnOff $mp.RealTimeProtectionEnabled)
Write-Pair 'Behavior monitoring' (Format-OnOff $mp.BehaviorMonitorEnabled)
Write-Pair 'Scan of downloads' (Format-OnOff $mp.IoavProtectionEnabled)
Write-Pair 'Network inspection' (Format-OnOff $mp.NISEnabled)
$tamper = Format-OnOff $mp.IsTamperProtected
if ($mp.TamperProtectionSource) { $tamper += ' (set by: {0})' -f $mp.TamperProtectionSource }
Write-Pair 'Tamper protection' $tamper
Write-Output ''

Write-Output '== Definitions and versions =='
Write-Pair 'Definitions' $mp.AntivirusSignatureVersion
Write-Pair 'Definitions updated' (Format-When $mp.AntivirusSignatureLastUpdated)
if ($neverUpdated) {
    Write-Pair 'Definitions age' ('never updated (the limit here is {0} days)' -f $MaxSignatureAgeDays)
} else {
    Write-Pair 'Definitions age' ('{0} days (the limit here is {1})' -f $age, $MaxSignatureAgeDays)
}
Write-Pair 'Engine' $mp.AMEngineVersion
Write-Pair 'Platform' $mp.AMProductVersion
Write-Output ''

Write-Output '== Scans =='
Write-Pair 'Last quick scan' (Format-When $mp.QuickScanEndTime)
Write-Pair 'Last full scan' (Format-When $mp.FullScanEndTime)
$asks = @()
if ($mp.QuickScanOverdue) { $asks += 'a quick scan is overdue' }
if ($mp.FullScanOverdue) { $asks += 'a full scan is overdue' }
if ($mp.FullScanRequired) { $asks += 'a full scan is needed to finish a clean-up' }
if ($mp.RebootRequired) { $asks += 'a restart is needed to finish a clean-up' }
if ($asks.Count -gt 0) { Write-Pair 'Defender says' ($asks -join '; ') }
Write-Output ''

if ($passive) {
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: Microsoft Defender is passive (mode "{0}") because another product is the antivirus: {1}.' -f $mode, ($othersOn -join ', '))
    } else {
        Write-Output ('Result: Microsoft Defender is passive (mode "{0}"): another product is the antivirus, and Windows does not say which.' -f $mode)
    }
    exit 0
}

$problems = @()
if (-not $mp.AntivirusEnabled) { $problems += 'the antivirus is off' }
if (-not $mp.RealTimeProtectionEnabled) { $problems += 'real-time protection is off' }
if ($neverUpdated) {
    $problems += 'the definitions were never updated'
} elseif ($age -gt $MaxSignatureAgeDays) {
    $problems += ('the definitions are {0} days old (limit {1})' -f $age, $MaxSignatureAgeDays)
}
if ($problems.Count -gt 0) {
    Write-Output ('Result: Microsoft Defender does not protect as it should: {0}.' -f ($problems -join '; '))
    exit 1
}
Write-Output ('Result: Microsoft Defender is the antivirus, real-time protection is on and the definitions are {0} days old.' -f $age)
exit 0
