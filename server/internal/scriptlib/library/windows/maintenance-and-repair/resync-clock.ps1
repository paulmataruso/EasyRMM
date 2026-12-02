<#
.SYNOPSIS
Synchronizes the computer's clock with its time source now, and shows how far off it was.

.DESCRIPTION
EasyRMM built-in script win.repair.resync-clock. Changes the computer: the Windows Time service is started if it is
stopped, and told to synchronize now, which sets the clock. How the service is configured (its start type, its
time source) is not changed, nothing else is touched and no restart is needed.
Exit code 0: the clock was synchronized. Exit code 1: it was not: the service is disabled or set not to synchronize,
or no time source answered.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# Numbers are written the same way on every computer, whatever its regional settings.
[System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

$w32tm = Join-Path $env:SystemRoot 'System32\w32tm.exe'

# How far this clock is from a time server, in seconds; a plus means this clock is behind. Nothing when the
# server did not answer. w32tm writes the sample as "10:48:29, +00.0997112s" in every language.
function Get-Offset {
    param([string]$Server)
    if (-not $Server) { return $null }
    $lines = Invoke-Native $w32tm @('/stripchart', ('/computer:{0}' -f $Server), '/samples:1', '/dataonly')
    foreach ($line in $lines) {
        if ($line -match ',\s*([+-]\d+[.,]\d+)s\s*$') { return [double]($Matches[1] -replace ',', '.') }
    }
    return $null
}

function Format-Offset {
    param($Seconds)
    if ($null -eq $Seconds) { return 'not measured' }
    return '{0:+0.000;-0.000;0.000} s' -f $Seconds
}

# The name of a time source as w32tm and the registry write it ("time.windows.com,0x9"), without its flags, and
# only when it is a plain host name or address: it is handed to w32tm as an argument.
function Get-ServerName {
    param([string]$Text)
    $name = ($Text.Trim() -split ',')[0].Trim()
    if ($name -match '^[A-Za-z0-9]([A-Za-z0-9._:-]*[A-Za-z0-9])?$') { return $name }
    # "Local CMOS Clock" and the like are no server to ask.
    return ''
}

$service = Get-Service -Name W32Time -ErrorAction SilentlyContinue
if (-not $service) {
    Write-Output 'Result: the clock was not synchronized: this computer has no Windows Time service.'
    exit 1
}

# How the service is set: by policy where there is one, else by its own settings.
$own = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters' -ErrorAction SilentlyContinue
$policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\W32Time\Parameters' -ErrorAction SilentlyContinue
$type = if ($policy -and $policy.Type) { [string]$policy.Type } else { [string]$own.Type }
$servers = if ($policy -and $policy.NtpServer) { [string]$policy.NtpServer } else { [string]$own.NtpServer }
$setTo = switch ($type) {
    'NTP' { 'the time servers {0}' -f $servers }
    'NT5DS' { 'the time of its domain' }
    'AllSync' { 'the time of its domain and the time servers {0}' -f $servers }
    'NoSync' { 'no synchronizing at all' }
    default { 'not known ({0})' -f $type }
}

Write-Output '== Windows Time service =='
Write-Pair 'Service' ('{0}, start type {1}' -f $service.Status, $service.StartType)
Write-Pair 'Set to follow' $setTo
Write-Output ''

if ($type -eq 'NoSync') {
    Write-Output 'Result: the clock was not synchronized: the Windows Time service is set not to synchronize (NoSync). This script does not change how it is set.'
    exit 1
}
if ([string]$service.StartType -eq 'Disabled') {
    Write-Output 'Result: the clock was not synchronized: the Windows Time service is disabled. This script does not change its start type.'
    exit 1
}

$startedHere = $false
if ([string]$service.Status -ne 'Running') {
    try {
        Start-Service -Name W32Time -ErrorAction Stop
        (Get-Service -Name W32Time).WaitForStatus('Running', [timespan]::FromSeconds(30))
        $startedHere = $true
        # It needs a moment to find its time source.
        Start-Sleep -Seconds 3
    } catch {
        Write-Output ('Result: the clock was not synchronized: the Windows Time service could not be started: {0}' -f (([string]$_.Exception.Message) -split "\r?\n")[0].Trim())
        exit 1
    }
}

Write-Output '== Synchronizing =='
if ($startedHere) { Write-Pair 'Service' 'was not running, and was started' }
# What to measure against: a time server it is set to, else the source it names itself (in a domain, a domain
# controller).
$server = ''
if ($type -in 'NTP', 'AllSync') { $server = Get-ServerName (($servers.Trim() -split '\s+')[0]) }
if (-not $server) { $server = Get-ServerName ([string](@(Invoke-Native $w32tm @('/query', '/source')) | Select-Object -First 1)) }
$before = Get-Offset $server
Write-Pair 'Offset before' ('{0}{1}' -f (Format-Offset $before), $(if ($server) { ' against ' + $server } else { '' }))

# A service that has just started may not have its source yet: asked up to three times, the later ones with a
# fresh look for sources.
$resyncExit = 1
$said = @()
foreach ($attempt in 1, 2, 3) {
    $arguments = if ($attempt -eq 1) { @('/resync') } else { @('/resync', '/rediscover') }
    $said = @(Invoke-Native $w32tm $arguments | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $resyncExit = $script:NativeExit
    if ($resyncExit -eq 0) { break }
    if ($attempt -lt 3) { Start-Sleep -Seconds 5 }
}
Write-Pair 'Windows says' ($said -join ' ')
$source = ([string](@(Invoke-Native $w32tm @('/query', '/source')) | Select-Object -First 1)).Trim()
if (-not $server) { $server = Get-ServerName $source }
$after = Get-Offset $server
Write-Pair 'Source now' $source
Write-Pair 'Offset now' ('{0}{1}' -f (Format-Offset $after), $(if ($server) { ' against ' + $server } else { '' }))
Write-Output 'A plus means this clock is behind the source. Windows closes a small gap little by little, not at once.'
Write-Output ''

$serviceText = if ($startedHere) { ' The Windows Time service was not running; it was started and left running.' } else { '' }
if ($resyncExit -ne 0) {
    Write-Output ('Result: the clock was not synchronized: Windows Time answered with code 0x{0:X8}. No time source may be reachable.{1}' -f $resyncExit, $serviceText)
    exit 1
}
if ($null -ne $before -and $null -ne $after) {
    Write-Output ('Result: the clock was synchronized with {0}; it was off by {1} and is now off by {2}.{3}' -f $source, (Format-Offset $before), (Format-Offset $after), $serviceText)
} else {
    Write-Output ('Result: the clock was synchronized with {0}; how far off it was could not be measured.{1}' -f $source, $serviceText)
}
exit 0
