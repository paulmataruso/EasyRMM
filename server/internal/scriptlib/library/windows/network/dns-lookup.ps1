<#
.SYNOPSIS
Looks a name up in DNS, asking the DNS servers themselves, and shows the answer and which server gave it.

.DESCRIPTION
EasyRMM built-in script win.network.dns-lookup. Read-only.
Exit code 0: a server answered with at least one record of the type asked for.
Exit code 1: the name does not exist, has no record of that type, or no server answered.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$Name,

    [ValidateSet('A', 'AAAA', 'CNAME', 'MX', 'TXT', 'NS', 'SRV', 'PTR', 'SOA')]
    [string]$Type = 'A',

    [ValidatePattern('^[A-Za-z0-9_:][A-Za-z0-9_.:-]{0,252}$')]
    [string]$Server
)

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-12} {1}' -f ($Name + ':'), $Value)
}

# What a record holds, as one line of text, by its type.
function Get-RecordText {
    param($Record)
    switch ("$($Record.Type)") {
        'A' { "$($Record.IPAddress)" }
        'AAAA' { "$($Record.IPAddress)" }
        'CNAME' { "$($Record.NameHost)" }
        'NS' { "$($Record.NameHost)" }
        'PTR' { "$($Record.NameHost)" }
        'MX' {
            # A mail server named "." is the agreed way to say that the domain takes no mail at all.
            $none = if ("$($Record.NameExchange)" -eq '.') { ' (the domain accepts no mail)' } else { '' }
            'preference {0}, mail server {1}{2}' -f $Record.Preference, $Record.NameExchange, $none
        }
        'SRV' { 'priority {0}, weight {1}, port {2}, target {3}' -f $Record.Priority, $Record.Weight, $Record.Port, $Record.NameTarget }
        'TXT' { '"{0}"' -f (@($Record.Strings) -join '') }
        'SOA' {
            'primary server {0}, responsible {1}, serial {2}, refresh {3}, retry {4}, expire {5}, default TTL {6}' -f $Record.PrimaryServer, $Record.NameAdministrator,
            $Record.SerialNumber, $Record.TimeToZoneRefresh, $Record.TimeToZoneFailureRetry, $Record.TimeToExpiration, $Record.DefaultTTL
        }
        default { '(a record of type {0})' -f $Record.Type }
    }
}

$Type = $Type.ToUpper()
$literal = $null
$nameIsAddress = [System.Net.IPAddress]::TryParse($Name, [ref]$literal) -and ($Name -match '^(\d{1,3}\.){3}\d{1,3}$' -or $Name -match ':')
if ($nameIsAddress -and -not $PSBoundParameters.ContainsKey('Type')) {
    # An address is looked up in reverse: the name that belongs to it.
    $Type = 'PTR'
}

if ($Server) {
    $servers = @($Server)
} else {
    $indexes = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $_.InterfaceIndex })
    # fec0:0:0:ffff::1 to ::3 are what Windows shows when an interface has no IPv6 DNS server at all.
    $servers = @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue | Where-Object { $indexes -contains $_.InterfaceIndex } | Sort-Object -Property AddressFamily | ForEach-Object { $_.ServerAddresses } | Where-Object { $_ -notlike 'fec0:0:0:ffff::*' } | Select-Object -Unique)
    if ($servers.Count -eq 0) {
        Write-Output 'Result: no DNS server is set on a connected adapter, and none was named with -Server.'
        exit 1
    }
}

Write-Pair 'Question' ('{0}, type {1}' -f $Name, $Type)

# One lookup that Windows answers by itself and sends nowhere, thrown away: the first call is slow to start, and
# the first server would look slow.
try { $null = Resolve-DnsName -Name 'localhost' -CacheOnly -ErrorAction SilentlyContinue } catch { $null = $_ }

# Each server is asked itself, as nslookup does: not the computer's cache and not its hosts file.
$outcome = ''
$records = @()
$answeredBy = ''
$elapsed = 0
$silent = @()
foreach ($candidate in $servers) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $problem = ''
    $all = @()
    try {
        $all = @(Resolve-DnsName -Name $Name -Type $Type -Server $candidate -DnsOnly -QuickTimeout -ErrorAction Stop)
    } catch {
        # The error's identifier is the same in every language; its message is not.
        $problem = ($_.FullyQualifiedErrorId -split ',')[0]
    }
    $watch.Stop()
    if ($problem -match 'ERROR_TIMEOUT') {
        $silent += '{0} did not answer in time' -f $candidate
        continue
    }
    if ($problem -match 'RCODE_SERVER_FAILURE') {
        $silent += '{0} answered with a server failure' -f $candidate
        continue
    }
    if ($problem -match 'RCODE_REFUSED') {
        $silent += '{0} refused the question' -f $candidate
        continue
    }
    if ($problem -match 'SocketException') {
        $silent += 'the server name {0} does not resolve' -f $candidate
        continue
    }
    $answeredBy = $candidate
    $elapsed = $watch.ElapsedMilliseconds
    if ($problem -match 'RCODE_NAME_ERROR') {
        $outcome = 'no such name'
    } elseif ($problem -match 'INFO_NO_RECORDS|RECORD_DOES_NOT_EXIST') {
        $outcome = 'no record'
    } elseif ($problem) {
        $outcome = 'failed: ' + $problem
    } else {
        $records = @($all | Where-Object { "$($_.Section)" -eq 'Answer' })
        $outcome = if (@($records | Where-Object { "$($_.Type)" -eq $Type }).Count -gt 0) { 'answer' } else { 'no record' }
    }
    break
}

foreach ($line in $silent) { Write-Pair 'Tried' $line }
if (-not $answeredBy) {
    Write-Output ''
    $which = if ($Server) { 'the server {0} gave no answer' -f $Server } elseif ($servers.Count -eq 1) { 'the computer''s DNS server gave no answer' } else { 'none of the computer''s {0} DNS servers gave an answer' -f $servers.Count }
    Write-Output ('Result: {0} ({1}) was not looked up: {2}.' -f $Name, $Type, $which)
    exit 1
}
$position = [array]::IndexOf($servers, $answeredBy) + 1
$whose = if ($Server) { 'named with -Server' } else { 'this computer''s DNS server {0} of {1}' -f $position, $servers.Count }
Write-Pair 'Server' ('{0} ({1})' -f $answeredBy, $whose)
Write-Pair 'Answered in' ('{0} ms' -f $elapsed)
Write-Output ''

switch -Regex ($outcome) {
    '^no such name$' {
        Write-Output ('Result: the name {0} does not exist, says {1}.' -f $Name, $answeredBy)
        exit 1
    }
    '^no record$' {
        if ($records.Count -gt 0) {
            Write-Output '== Answer =='
            foreach ($record in $records) { Write-Output ('{0}  TTL {1}  {2}  {3}' -f $record.Name, $record.TTL, $record.Type, (Get-RecordText $record)) }
            Write-Output ''
        }
        Write-Output ('Result: {0} has no {1} record, says {2}.' -f $Name, $Type, $answeredBy)
        exit 1
    }
    '^failed' {
        Write-Output ('Result: {0} ({1}) was not looked up: {2} answered with an error ({3}).' -f $Name, $Type, $answeredBy, ($outcome -replace '^failed: ', ''))
        exit 1
    }
}

Write-Output '== Answer =='
$most = 100
foreach ($record in @($records | Select-Object -First $most)) {
    Write-Output ('{0}  TTL {1}  {2}  {3}' -f $record.Name, $record.TTL, $record.Type, (Get-RecordText $record))
}
if ($records.Count -gt $most) { Write-Output ('... and {0} more records.' -f ($records.Count - $most)) }
Write-Output ''

$wanted = @($records | Where-Object { "$($_.Type)" -eq $Type })
$noun = if ($wanted.Count -eq 1) { 'record' } else { 'records' }
$first = Get-RecordText $wanted[0]
if ($first.Length -gt 80) { $first = $first.Substring(0, 80) + '...' }
$more = if ($wanted.Count -gt 1) { ', the first: ' } else { ': ' }
Write-Output ('Result: {0} has {1} {2} {3}{4}{5} (from {6}).' -f $Name, $wanted.Count, $Type, $noun, $more, $first, $answeredBy)
exit 0
