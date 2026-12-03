<#
.SYNOPSIS
Lists the monitors connected to this computer: maker, model, serial number, year, size and kind of connection.

.DESCRIPTION
EasyRMM built-in script win.hardware.monitors. Read-only.
It shows what each monitor tells Windows about itself (its EDID). A virtual machine, and a monitor behind some
adapters and KVM switches, tell nothing: then the script says so.
Exit code 0 always.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Get-Bounded {
    # The instances of a CIM class, asked for on a second thread and waited for no longer than the limit. A broken
    # WMI repository can leave a question unanswered for ever; then the script says so and fails, instead of
    # waiting for its whole timeout. An error (a class that is missing) is raised to the caller as usual.
    param([string]$ClassName, [string]$Namespace = 'root\cimv2', [string]$Filter = '', [int]$Seconds = 90)
    $shell = [powershell]::Create()
    [void]$shell.AddCommand('Get-CimInstance').AddParameter('Namespace', $Namespace).AddParameter('ClassName', $ClassName).AddParameter('ErrorAction', 'Stop')
    if ($Filter -ne '') { [void]$shell.AddParameter('Filter', $Filter) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        Write-Output ('Result: Windows did not answer in {0} seconds when asked for {1}, so this could not be read. Its management service (WMI) may be damaged.' -f $Seconds, $ClassName)
        exit 1
    }
    try { $shell.EndInvoke($pending) } finally { $shell.Dispose() }
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertFrom-Codes {
    # The monitor's texts come as lists of character codes, filled up with zeros.
    param($Codes)
    $text = -join (@($Codes) | Where-Object { $_ -and [int]$_ -ge 32 -and [int]$_ -le 126 } | ForEach-Object { [char][int]$_ })
    $text.Trim()
}

function Get-MonitorData {
    # The instances of one of the monitor driver's classes, by monitor; nothing where the class does not answer.
    param([string]$ClassName)
    $byName = @{}
    try {
        foreach ($instance in @(Get-Bounded -Namespace 'root\wmi' -ClassName $ClassName)) {
            $byName["$($instance.InstanceName)"] = $instance
        }
    } catch {
        $byName = @{}
    }
    $byName
}

# Makers by the three letters they are registered with; a monitor names its maker only by them.
$makers = @{
    ACI = 'ASUS'; ACR = 'Acer'; AOC = 'AOC'; APP = 'Apple'; AUO = 'AU Optronics'; AUS = 'ASUS'; BNQ = 'BenQ'; BOE = 'BOE'; CMN = 'Chimei Innolux'
    DEL = 'Dell'; EIZ = 'Eizo'; ENC = 'Eizo'; FUS = 'Fujitsu'; GBT = 'Gigabyte'; GSM = 'LG'; HKC = 'HKC'; HPN = 'HP'; HWP = 'HP'; IVM = 'iiyama'
    LEN = 'Lenovo'; LGD = 'LG Display'; MED = 'Medion'; MEI = 'Panasonic'; MSI = 'MSI'; NEC = 'NEC'; PHL = 'Philips'; SAM = 'Samsung'
    SDC = 'Samsung Display'; SEC = 'Samsung'; SHP = 'Sharp'; SNY = 'Sony'; TSB = 'Toshiba'; VSC = 'ViewSonic'
}
# How the monitor is connected, as the graphics driver numbers it.
$connections = @{
    '0' = 'VGA'; '1' = 'S-Video'; '2' = 'composite video'; '3' = 'component video'; '4' = 'DVI'; '5' = 'HDMI'; '6' = 'LVDS (built-in panel)'
    '8' = 'D-Jpn'; '9' = 'SDI'; '10' = 'DisplayPort'; '11' = 'DisplayPort (built-in panel)'; '12' = 'UDI'; '13' = 'UDI (built-in panel)'
    '14' = 'SDTV dongle'; '15' = 'Miracast (wireless)'; '16' = 'indirect (USB or dock)'; '2147483648' = 'built-in panel'
}

$identities = Get-MonitorData 'WmiMonitorID'
if ($identities.Count -eq 0) {
    Write-Output 'Result: does not apply: no monitor tells Windows who it is here (none is connected, or this is a virtual machine).'
    exit 0
}
$sizes = Get-MonitorData 'WmiMonitorBasicDisplayParams'
$links = Get-MonitorData 'WmiMonitorConnectionParams'

$rows = @($identities.Keys | Sort-Object | ForEach-Object {
        $identity = $identities[$_]
        $code = (ConvertFrom-Codes $identity.ManufacturerName).ToUpperInvariant()
        $maker = if ($makers.ContainsKey($code)) { '{0} ({1})' -f $makers[$code], $code } elseif ($code -ne '') { $code } else { 'not reported' }
        $model = ConvertFrom-Codes $identity.UserFriendlyName
        $serial = ConvertFrom-Codes $identity.SerialNumberID
        $year = [int]$identity.YearOfManufacture
        # The size is the picture's width and height in centimetres; a projector reports none.
        $size = 'not reported'
        if ($sizes.ContainsKey($_)) {
            $width = [double]$sizes[$_].MaxHorizontalImageSize
            $height = [double]$sizes[$_].MaxVerticalImageSize
            if ($width -gt 0 -and $height -gt 0) {
                $size = '{0} inch ({1} x {2} cm)' -f [math]::Round([math]::Sqrt($width * $width + $height * $height) / 2.54, 1), $width, $height
            }
        }
        $connection = 'not reported'
        if ($links.ContainsKey($_)) {
            $technology = "$($links[$_].VideoOutputTechnology)"
            if ($connections.ContainsKey($technology)) { $connection = $connections[$technology] }
        }
        [pscustomobject]@{
            Maker      = $maker
            Model      = if ($model -ne '') { $model } else { 'not reported' }
            Serial     = if ($serial -ne '' -and $serial -ne '0') { $serial } else { 'not reported' }
            Year       = if ($year -gt 1990) { $year } else { 'not reported' }
            Size       = $size
            Connection = $connection
            'In use'   = if ($identity.Active) { 'yes' } else { 'no' }
        }
    })

Write-Output '== Monitors =='
Write-Table $rows
Write-Output ''
$labels = @($rows | ForEach-Object {
        $parts = @(($_.Maker -replace ' \(.*$', ''), $_.Model) | Where-Object { $_ -ne 'not reported' }
        if (@($parts).Count -gt 0) { $parts -join ' ' } else { 'maker and model not reported' }
    })
Write-Output ('Result: monitors that report themselves: {0} ({1}).' -f $rows.Count, ($labels -join ', '))
exit 0
