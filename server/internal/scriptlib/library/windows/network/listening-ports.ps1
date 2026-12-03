<#
.SYNOPSIS
Lists the TCP ports this computer listens on and its open UDP ports, each with its program and services.

.DESCRIPTION
EasyRMM built-in script win.network.listening-ports. Read-only.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The lines of a table, without the empty ones around it. The first line keeps its leading spaces: a column of
# numbers is set to the right, and its heading with it.
function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

$most = 150

# The program behind a process number, and the services that run inside it (a service host runs several).
$programs = @{}
foreach ($process in @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, Name)) {
    $programs[[int]$process.ProcessId] = $process.Name
}
$hosted = @{}
foreach ($service in @(Get-CimInstance -ClassName Win32_Service -Filter 'ProcessId > 0' -Property Name, ProcessId)) {
    $id = [int]$service.ProcessId
    if (-not $hosted.ContainsKey($id)) { $hosted[$id] = @() }
    $hosted[$id] += $service.Name
}

# One row for each port and program, with every address it is open on.
function Get-PortRow {
    param($Endpoints)
    $Endpoints | Group-Object -Property LocalPort, OwningProcess | ForEach-Object {
        $one = $_.Group[0]
        $id = [int]$one.OwningProcess
        $names = @($hosted[$id] | Where-Object { $_ } | Sort-Object)
        $inside = if ($names.Count -gt 6) { ($names[0..5] -join ', ') + (' and {0} more' -f ($names.Count - 6)) } else { $names -join ', ' }
        [pscustomobject]@{
            Port     = [int]$one.LocalPort
            Address  = @($_.Group | ForEach-Object { $_.LocalAddress } | Sort-Object -Unique) -join ', '
            Program  = if ($programs.ContainsKey($id)) { $programs[$id] } elseif ($id -eq 0) { 'System Idle Process' } else { '(ended)' }
            PID      = $id
            Services = $inside
        }
    } | Sort-Object -Property Port, Program
}

$tcp = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)
$udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)
$tcpRows = @(Get-PortRow $tcp)
$udpRows = @(Get-PortRow $udp)

Write-Output '== TCP ports that listen =='
if ($tcpRows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($tcpRows | Select-Object -First $most)
    if ($tcpRows.Count -gt $most) { Write-Output ('... and {0} more.' -f ($tcpRows.Count - $most)) }
}
Write-Output ''

Write-Output '== UDP ports that are open =='
if ($udpRows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($udpRows | Select-Object -First $most)
    if ($udpRows.Count -gt $most) { Write-Output ('... and {0} more.' -f ($udpRows.Count - $most)) }
}
Write-Output ''
Write-Output 'The addresses 0.0.0.0 and :: stand for every address of the computer; 127.0.0.1 and ::1 are reachable only from the computer itself.'
Write-Output 'Whether a port can be reached from outside also depends on the firewall, which is not looked at here.'
Write-Output ''

$holders = @(@($tcpRows) + @($udpRows) | ForEach-Object { $_.PID } | Sort-Object -Unique)
$tcpPorts = @($tcpRows | ForEach-Object { $_.Port } | Sort-Object -Unique)
$udpPorts = @($udpRows | ForEach-Object { $_.Port } | Sort-Object -Unique)
Write-Output ('Result: {0} TCP ports listen and {1} UDP ports are open, held by {2} processes.' -f $tcpPorts.Count, $udpPorts.Count, $holders.Count)
exit 0
