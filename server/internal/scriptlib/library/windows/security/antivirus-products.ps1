<#
.SYNOPSIS
Lists the antivirus products registered with Windows: which is on, and whether its definitions are up to date.

.DESCRIPTION
EasyRMM built-in script win.security.antivirus-products. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$os = Get-CimInstance -ClassName Win32_OperatingSystem

if ($os.ProductType -ne 1) {
    # Windows Server has no Security Center, so no product registers there. What can be asked is Microsoft Defender.
    Write-Output 'Windows Server has no Security Center, so antivirus products do not register with Windows here. Microsoft Defender is reported instead; another product, if there is one, cannot be seen.'
    Write-Output ''
    $service = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'WinDefend'"
    if ($null -eq $service) {
        Write-Output 'Result: Microsoft Defender is not installed on this server; another antivirus cannot be seen from Windows.'
        exit 0
    }
    $program = ([string]$service.PathName).Trim('"')
    $mp = $null
    if (Get-Command -Name Get-MpComputerStatus -ErrorAction SilentlyContinue) {
        try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { $mp = $null }
    }
    if ($null -eq $mp) {
        Write-Table @([pscustomobject]@{ Product = 'Microsoft Defender Antivirus'; State = 'off (service {0})' -f $service.State.ToLower(); Definitions = 'not read'; Program = $program })
        Write-Output ''
        Write-Output 'Result: Microsoft Defender is installed but not running; another antivirus cannot be seen from Windows.'
        exit 0
    }
    $mode = [string]$mp.AMRunningMode
    $state = if ($mode -match 'Passive|EDR') { 'passive ({0})' -f $mode } elseif ($mp.RealTimeProtectionEnabled) { 'on' } else { 'on, but real-time protection is OFF' }
    $age = [int][math]::Min([double]$mp.AntivirusSignatureAge, 99999)
    $definitions = if ($age -ge 99999) { 'never updated' } else { '{0} days old ({1})' -f $age, $mp.AntivirusSignatureVersion }
    Write-Table @([pscustomobject]@{ Product = 'Microsoft Defender Antivirus'; State = $state; Definitions = $definitions; Program = $program })
    Write-Output ''
    Write-Output ('Result: Microsoft Defender is {0}; its definitions are {1}.' -f $state, $definitions)
    exit 0
}

$products = $null
try {
    $products = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop)
} catch {
    Write-Output ('Result: the Security Center of this computer does not answer, so the registered products cannot be listed. Windows says: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
if ($products.Count -eq 0) {
    Write-Output 'Result: no antivirus product is registered with Windows on this computer.'
    exit 0
}

# The state is a number whose hexadecimal digits each say one thing: the fourth from the right whether the product
# is on (1), off (0), snoozed (2) or expired (3); the second from the right whether its definitions are current (0).
$rows = @($products | Sort-Object -Property displayName | ForEach-Object {
        $state = [uint32]$_.productState
        $on = switch ($state -band 0xF000) {
            0x0000 { 'off' }
            0x1000 { 'on' }
            0x2000 { 'snoozed' }
            0x3000 { 'expired' }
            default { 'unknown' }
        }
        $since = [datetime]::MinValue
        $sinceText = ''
        if ([datetime]::TryParse([string]$_.timestamp, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$since)) {
            $sinceText = $since.ToString('yyyy-MM-dd HH:mm')
        }
        [pscustomobject]@{
            Product       = $_.displayName
            State         = $on
            Definitions   = if (($state -band 0x00F0) -eq 0) { 'up to date' } else { 'OUT OF DATE' }
            'State since' = $sinceText
            Program       = [Environment]::ExpandEnvironmentVariables([string]$_.pathToSignedReportingExe)
        }
    })

Write-Output '== Antivirus products registered with Windows =='
Write-Table $rows
Write-Output ''

$active = @($rows | Where-Object { $_.State -eq 'on' })
$names = ($active | ForEach-Object { '{0} ({1})' -f $_.Product, $_.Definitions.ToLower() }) -join ', '
$registered = if ($rows.Count -eq 1) { '1 antivirus product is registered' } else { '{0} antivirus products are registered' -f $rows.Count }
if ($active.Count -eq 0) {
    Write-Output ('Result: {0} and NONE is on.' -f $registered)
} else {
    Write-Output ('Result: {0}; on: {1}.' -f $registered, $names)
}
exit 0
