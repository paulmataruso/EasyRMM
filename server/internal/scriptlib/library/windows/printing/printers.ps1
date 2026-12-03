<#
.SYNOPSIS
Lists the computer's printers, the ports they print to and the printer drivers installed, and the print spooler's state.

.DESCRIPTION
EasyRMM built-in script win.printing.printers. Read-only.
It lists the printers of the computer itself. A printer that one user connected to for themselves is not among them:
the script "Printers each user has connected" lists those.
Exit code 0: the printers were listed, also when there are none or the print spooler is not running.
Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# A driver's version is four numbers of 16 bits packed into one of 64.
function Format-DriverVersion {
    param($Value)
    $number = [long]$Value
    if ($number -le 0) { return '-' }
    '{0}.{1}.{2}.{3}' -f (($number -shr 48) -band 0xFFFF), (($number -shr 32) -band 0xFFFF), (($number -shr 16) -band 0xFFFF), ($number -band 0xFFFF)
}

Write-Output '== Print spooler =='
$spooler = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
if ($null -eq $spooler) {
    Write-Output 'This Windows has no print spooler service.'
    Write-Output ''
    Write-Output 'Result: this computer has no print spooler, so it has no printers.'
    exit 0
}
Write-Output ('State: {0}. Start type: {1}.' -f $spooler.State, $spooler.StartMode)
Write-Output ''
if ($spooler.State -ne 'Running') {
    Write-Output ('Result: the print spooler is not running (state {0}, start type {1}), so the printers cannot be listed and nothing can print.' -f $spooler.State, $spooler.StartMode)
    exit 0
}
if (-not (Get-Command -Name Get-Printer -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: this Windows has no print management commands (Get-Printer), so the printers cannot be listed.'
    exit 0
}

$printers = @(Get-Printer | Sort-Object -Property Name)
$ports = @(Get-PrinterPort)
$drivers = @(Get-PrinterDriver | Sort-Object -Property Name, PrinterEnvironment)

Write-Output '== Printers =='
if ($printers.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($printers | ForEach-Object {
        [pscustomobject]@{
            Printer = $_.Name
            Driver  = $_.DriverName
            Port    = $_.PortName
            Shared  = if ($_.Shared) { 'as ' + $_.ShareName } else { 'no' }
            Status  = "$($_.PrinterStatus)"
            Jobs    = $_.JobCount
            Kind    = if ("$($_.Type)" -eq 'Connection') { 'connection to ' + $_.ComputerName } else { 'local' }
        }
    })
}
Write-Output ''

Write-Output '== Ports the printers use =='
$usedPorts = @($ports | Where-Object { $port = $_; @($printers | Where-Object { $_.PortName -eq $port.Name }).Count -gt 0 } | Sort-Object -Property Name)
if ($usedPorts.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($usedPorts | ForEach-Object {
        # Protocol 1 is RAW (a plain connection, usually to port 9100), 2 is LPR (a queue on the printer).
        $protocol = '-'
        if ($_.Protocol -eq 1) { $protocol = 'RAW, port {0}' -f $_.PortNumber }
        if ($_.Protocol -eq 2) { $protocol = 'LPR, queue {0}' -f $_.LprQueueName }
        [pscustomobject]@{
            Port     = $_.Name
            Kind     = $_.Description
            Address  = if ($_.PrinterHostAddress) { $_.PrinterHostAddress } else { '-' }
            Protocol = $protocol
            SNMP     = if ($null -eq $_.SNMPEnabled) { '-' } elseif ($_.SNMPEnabled) { 'on' } else { 'off' }
        }
    })
}
Write-Output ''

Write-Output '== Printer drivers installed =='
if ($drivers.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($drivers | ForEach-Object {
        $driver = $_
        [pscustomobject]@{
            Driver   = $_.Name
            Type     = $_.MajorVersion
            Version  = Format-DriverVersion $_.DriverVersion
            Maker    = $_.Manufacturer
            For      = $_.PrinterEnvironment
            'In use' = if (@($printers | Where-Object { $_.DriverName -eq $driver.Name }).Count -gt 0) { 'yes' } else { 'no' }
        }
    })
    Write-Output 'Type 4 is the newer driver model (Windows 8 and later); type 3 is the older one.'
}
Write-Output ''

$shared = @($printers | Where-Object { $_.Shared }).Count
# What PrinterStatus says about a printer that can print: anything else is worth a look.
$notReady = @($printers | Where-Object { @('Normal', 'Printing', 'Processing', 'Waiting', 'Busy', 'IOActive', 'WarmingUp', 'Initializing', 'PowerSave', 'TonerLow') -notcontains "$($_.PrinterStatus)" })
$noun = if ($printers.Count -eq 1) { 'printer' } else { 'printers' }
$text = '{0} {1} ({2} shared), {3} drivers installed, the print spooler is running' -f $printers.Count, $noun, $shared, $drivers.Count
if ($notReady.Count -gt 0) {
    $text += '; not ready: {0}' -f (($notReady | ForEach-Object { '{0} ({1})' -f $_.Name, $_.PrinterStatus }) -join ', ')
}
Write-Output ('Result: {0}.' -f $text)
exit 0
