<#
.SYNOPSIS
Adds a network printer for every user of the computer, on a standard TCP/IP port to the printer's address.

.DESCRIPTION
EasyRMM built-in script win.printing.add-network-printer. Changes the computer: a printer called -Name is added that
prints to -Address with the driver -DriverName, and a standard TCP/IP port to that address is made when there is none
yet. The driver must be installed already: the script installs none. Nothing else is touched, and no restart is needed.
Running it again with the same values changes nothing. With -WhatIf it only says what it would do.
Exit code 0: the printer was added (or would be), or is there already with this driver and address.
Exit code 1: an argument is missing or not usable, the driver is not installed, a different printer has the name,
or Windows refused.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name = '',

    [string]$Address = '',

    [string]$DriverName = ''
)

$ErrorActionPreference = 'Stop'

# -WhatIf also applies to the modules PowerShell loads on the way: load them first, with the preference off for that.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    Import-Module -Name PrintManagement -ErrorAction SilentlyContinue
    $WhatIfPreference = $true
}

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# An IPv4 address, an IPv6 address or a host name: nothing else gets near the spooler.
function Test-Address {
    param([string]$Value)
    if ($Value -match '^\d{1,3}(\.\d{1,3}){3}$') {
        return @($Value.Split('.') | Where-Object { [int]$_ -gt 255 }).Count -eq 0
    }
    if ($Value.Contains(':')) {
        $parsed = $null
        return [System.Net.IPAddress]::TryParse($Value, [ref]$parsed) -and $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6
    }
    # Labels of letters, digits, dashes and (as Windows allows) underscores, 253 characters at most, and not all
    # digits: that is a mistyped address.
    $Value.Length -le 253 -and $Value -match '^[A-Za-z0-9]([A-Za-z0-9_-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]{0,61}[A-Za-z0-9])?)*$' -and $Value -notmatch '^[\d.]+$'
}

$Name = $Name.Trim()
$Address = $Address.Trim()
$DriverName = $DriverName.Trim()
$missing = @()
if ($Name -eq '') { $missing += '-Name' }
if ($Address -eq '') { $missing += '-Address' }
if ($DriverName -eq '') { $missing += '-DriverName' }
if ($missing.Count -gt 0) {
    Write-Output ('Result: nothing was added: missing {0}. Give the printer''s name, its address and the name of an installed driver.' -f ($missing -join ', '))
    exit 1
}
if ($Name.Length -gt 220 -or $Name -match '[\\,]') {
    Write-Output ('Result: nothing was added: "{0}" cannot be a printer''s name. A name has at most 220 characters and no backslash or comma.' -f $Name)
    exit 1
}
if (-not (Test-Address $Address)) {
    Write-Output ('Result: nothing was added: "{0}" is not an IP address or a host name.' -f $Address)
    exit 1
}

$spooler = Get-CimInstance -ClassName Win32_Service -Filter "Name = 'Spooler'"
if ($null -eq $spooler -or $spooler.State -ne 'Running') {
    $state = if ($null -eq $spooler) { 'missing' } else { $spooler.State }
    Write-Output ('Result: nothing was added: the print spooler is not running (state: {0}). Without it Windows has no printers.' -f $state)
    exit 1
}
if (-not (Get-Command -Name Add-Printer -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: nothing was added: this Windows has no print management commands (Add-Printer).'
    exit 1
}

# The driver must be there already, under exactly this name.
$drivers = @(Get-PrinterDriver | Sort-Object -Property Name, PrinterEnvironment)
$driver = @($drivers | Where-Object { $_.Name -eq $DriverName })
if ($driver.Count -eq 0) {
    Write-Output ('No printer driver called "{0}" is installed. The drivers installed:' -f $DriverName)
    if ($drivers.Count -gt 0) {
        Write-Table ($drivers | Select-Object -Property Name, @{ Name = 'Type'; Expression = { $_.MajorVersion } }, @{ Name = 'For'; Expression = { $_.PrinterEnvironment } })
    } else {
        Write-Output 'None.'
    }
    Write-Output ''
    Write-Output ('Result: nothing was added: the driver "{0}" is not installed, and this script installs none. Install the printer''s driver first, or use one of the drivers listed.' -f $DriverName)
    exit 1
}
$DriverName = $driver[0].Name

$ports = @(Get-PrinterPort)
$printers = @(Get-Printer)
$existing = @($printers | Where-Object { $_.Name -eq $Name })
if ($existing.Count -gt 0) {
    $printer = $existing[0]
    $itsPort = @($ports | Where-Object { $_.Name -eq $printer.PortName })
    $itsAddress = if ($itsPort.Count -gt 0) { "$($itsPort[0].PrinterHostAddress)" } else { '' }
    if ($printer.DriverName -eq $DriverName -and $itsAddress -eq $Address) {
        Write-Output ('Result: nothing was changed: the printer {0} is there already, with the driver {1} on the port {2} to {3}.' -f $printer.Name, $printer.DriverName, $printer.PortName, $Address)
        exit 0
    }
    Write-Output ('Result: nothing was added: a different printer is called {0} already (driver {1}, port {2}{3}). Remove it first, or choose another name.' -f $printer.Name, $printer.DriverName, $printer.PortName, $(if ($itsAddress -ne '') { ' to ' + $itsAddress } else { '' }))
    exit 1
}

# A standard TCP/IP port to this address is used when there is one; otherwise one is made, named as Windows names them.
$port = @($ports | Where-Object { "$($_.PrinterHostAddress)" -eq $Address } | Sort-Object -Property Name)
$makePort = $port.Count -eq 0
$portName = if ($makePort) { 'IP_' + $Address } else { $port[0].Name }
if ($makePort -and @($ports | Where-Object { $_.Name -eq $portName }).Count -gt 0) {
    Write-Output ('Result: nothing was added: a port called {0} exists already and does not go to {1}. Remove or rename that port first.' -f $portName, $Address)
    exit 1
}

# Does anything answer there? Only a hint: a printer that is switched off can still be added.
$answer = 'nothing answered on port 9100 within 3 seconds (the printer may be off, or the address wrong)'
$target = $null
try {
    $target = @([System.Net.Dns]::GetHostAddresses($Address))[0]
} catch {
    $answer = 'this computer cannot resolve the name {0} (check the name, or use the IP address)' -f $Address
}
if ($null -ne $target) {
    $client = New-Object System.Net.Sockets.TcpClient($target.AddressFamily)
    try {
        $attempt = $client.BeginConnect($target, 9100, $null, $null)
        if ($attempt.AsyncWaitHandle.WaitOne(3000) -and $client.Connected) { $answer = 'a device answers on port 9100' }
    } catch {
        $answer = 'could not be reached: {0}' -f $_.Exception.Message
    } finally {
        $client.Close()
    }
}

Write-Output ('Printer:  {0}' -f $Name)
Write-Output ('Driver:   {0}' -f $DriverName)
Write-Output ('Port:     {0} to {1} ({2})' -f $portName, $Address, $(if ($makePort) { 'will be made: RAW, port 9100' } else { 'exists already' }))
Write-Output ('Address:  {0}' -f $answer)
Write-Output ''

if (-not $PSCmdlet.ShouldProcess(('the printer {0} on {1}' -f $Name, $Address), 'add')) {
    Write-Output ('Result: nothing was changed (dry run): the printer {0} would be added with the driver {1} on the port {2} to {3}.' -f $Name, $DriverName, $portName, $Address)
    exit 0
}

if ($makePort) { Add-PrinterPort -Name $portName -PrinterHostAddress $Address }
try {
    Add-Printer -Name $Name -DriverName $DriverName -PortName $portName
} catch {
    # Leave nothing half done: a port made for a printer that was not added is taken away again.
    if ($makePort) { Remove-PrinterPort -Name $portName -ErrorAction SilentlyContinue }
    Write-Output ('Result: the printer {0} was NOT added: {1}' -f $Name, $_.Exception.Message)
    exit 1
}
$added = @(Get-Printer | Where-Object { $_.Name -eq $Name })
if ($added.Count -eq 0) {
    Write-Output ('Result: the printer {0} was NOT added: Windows reported no error, but the printer is not there.' -f $Name)
    exit 1
}
Write-Output ('Result: the printer {0} was added for every user of this computer, with the driver {1} on the port {2} to {3}; {4}.' -f $Name, $DriverName, $portName, $Address, $answer)
exit 0
