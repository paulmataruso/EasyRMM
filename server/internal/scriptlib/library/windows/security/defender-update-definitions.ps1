<#
.SYNOPSIS
Makes Microsoft Defender fetch and install its newest definitions, and shows the versions before and after.

.DESCRIPTION
EasyRMM built-in script win.security.defender-update-definitions. Changes the computer: Microsoft Defender's
definitions, and its engine when Microsoft ships a new one with them, are updated. Nothing else is touched and no
restart is needed.
Exit code 0: the definitions are the newest (updated now, or they already were), or Defender is not in use here.
Exit code 1: the update failed.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# The update reports its progress, which has nowhere to go without a window.
$ProgressPreference = 'SilentlyContinue'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param($Date)
    if ($null -eq $Date -or $Date.Year -lt 1990) { return 'never' }
    $Date.ToString('yyyy-MM-dd HH:mm')
}

$service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
if ($null -eq $service -or -not (Get-Command -Name Update-MpSignature -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Microsoft Defender is not installed on this computer; nothing was updated.'
    exit 0
}

$before = $null
try { $before = Get-MpComputerStatus -ErrorAction Stop } catch { $before = $null }
if ($null -eq $before -or [string]$before.AMRunningMode -eq 'Not running') {
    # Defender's service is stopped where another product is the antivirus.
    $defenderGuid = '{D68DDC3A-831F-4FAE-9E44-DA132C1ACF46}'
    $othersOn = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue |
            Where-Object { $_.instanceGuid -ne $defenderGuid -and ([uint32]$_.productState -band 0xF000) -eq 0x1000 } |
            ForEach-Object { $_.displayName } | Sort-Object -Unique)
    if ($othersOn.Count -gt 0) {
        Write-Output ('Result: Microsoft Defender is off because another product is the antivirus ({0}); nothing was updated.' -f ($othersOn -join ', '))
        exit 0
    }
    Write-Output ('Result: Microsoft Defender is not running (its service is {0}), so its definitions cannot be updated.' -f $service.State.ToLower())
    exit 1
}

$failure = ''
try {
    Update-MpSignature -ErrorAction Stop
} catch {
    $failure = '{0} ({1})' -f $_.Exception.Message.Trim(), $_.FullyQualifiedErrorId
}

$after = $null
try { $after = Get-MpComputerStatus -ErrorAction Stop } catch { $after = $before }

Write-Output '== Microsoft Defender definitions =='
Write-Table @(
    [pscustomobject]@{ Item = 'Definitions'; Before = $before.AntivirusSignatureVersion; After = $after.AntivirusSignatureVersion }
    [pscustomobject]@{ Item = 'Definitions updated'; Before = (Format-When $before.AntivirusSignatureLastUpdated); After = (Format-When $after.AntivirusSignatureLastUpdated) }
    [pscustomobject]@{ Item = 'Engine'; Before = $before.AMEngineVersion; After = $after.AMEngineVersion }
    [pscustomobject]@{ Item = 'Platform'; Before = $before.AMProductVersion; After = $after.AMProductVersion }
)
Write-Output ''

if ($failure) {
    Write-Output ('Result: the update failed. Windows says: {0}' -f $failure)
    exit 1
}
if ($after.AntivirusSignatureVersion -ne $before.AntivirusSignatureVersion) {
    Write-Output ('Result: the definitions were updated from {0} to {1}.' -f $before.AntivirusSignatureVersion, $after.AntivirusSignatureVersion)
} else {
    Write-Output ('Result: the definitions were already the newest ({0}); nothing had to be installed.' -f $after.AntivirusSignatureVersion)
}
exit 0
