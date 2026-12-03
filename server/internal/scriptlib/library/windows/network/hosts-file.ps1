<#
.SYNOPSIS
Lists the entries of the hosts file that are in force (not the comments), with their line numbers.

.DESCRIPTION
EasyRMM built-in script win.network.hosts-file. Read-only.
Exit code 0 always, unless Windows cannot be asked at all; a hosts file without entries, or none, is not a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-13} {1}' -f ($Name + ':'), $Value)
}

# Windows reads the hosts file from the folder this value names; it is the usual one unless somebody changed it.
$usual = Join-Path -Path $env:SystemRoot -ChildPath 'System32\drivers\etc'
$folder = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' -Name DataBasePath -ErrorAction SilentlyContinue).DataBasePath
if (-not $folder) { $folder = $usual }
$folder = [System.Environment]::ExpandEnvironmentVariables($folder).TrimEnd('\')
$file = Join-Path -Path $folder -ChildPath 'hosts'

Write-Pair 'Hosts file' $file
if ($folder -ne $usual.TrimEnd('\')) {
    Write-Output ('Mind: this is not the usual place ({0}). The registry value DataBasePath was changed.' -f $usual)
}
if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
    Write-Output ''
    Write-Output 'Result: there is no hosts file, so no entries are in force.'
    exit 0
}
$item = Get-Item -LiteralPath $file -Force
Write-Pair 'Last changed' $item.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
Write-Pair 'Size' ('{0} bytes' -f $item.Length)
Write-Output ''

# An entry is an address and one or more names; whatever follows a # is a comment.
$entries = @()
$odd = @()
$number = 0
foreach ($line in [System.IO.File]::ReadAllLines($file)) {
    $number++
    $text = ($line -replace '#.*$', '').Trim()
    if (-not $text) { continue }
    $parts = @($text -split '\s+')
    $address = $null
    # IPAddress.TryParse alone takes "1" for 0.0.0.1, so the shape is checked first.
    $shaped = $parts[0] -match '^(\d{1,3}\.){3}\d{1,3}$' -or $parts[0] -match ':'
    if ($parts.Count -ge 2 -and $shaped -and [System.Net.IPAddress]::TryParse($parts[0], [ref]$address)) {
        $entries += [pscustomobject]@{ Line = $number; Address = $parts[0]; Names = @($parts[1..($parts.Count - 1)]) }
    } else {
        $odd += [pscustomobject]@{ Line = $number; Text = $text }
    }
}

$most = 200
Write-Output '== Entries in force =='
if ($entries.Count -eq 0) {
    Write-Output 'None.'
} else {
    $width = [math]::Max(7, ($entries | ForEach-Object { $_.Address.Length } | Measure-Object -Maximum).Maximum)
    Write-Output (('{0,5}  {1,-' + $width + '}  {2}') -f 'Line', 'Address', 'Names')
    foreach ($entry in @($entries | Select-Object -First $most)) {
        Write-Output (('{0,5}  {1,-' + $width + '}  {2}') -f $entry.Line, $entry.Address, ($entry.Names -join ' '))
    }
    if ($entries.Count -gt $most) { Write-Output ('... and {0} more entries.' -f ($entries.Count - $most)) }
}
Write-Output ''

if ($odd.Count -gt 0) {
    Write-Output '== Lines that are neither an entry nor a comment (Windows ignores them) =='
    foreach ($entry in @($odd | Select-Object -First 20)) {
        $shown = if ($entry.Text.Length -gt 120) { $entry.Text.Substring(0, 120) + '...' } else { $entry.Text }
        Write-Output ('{0,5}  {1}' -f $entry.Line, $shown)
    }
    if ($odd.Count -gt 20) { Write-Output ('... and {0} more lines.' -f ($odd.Count - 20)) }
    Write-Output ''
}

if ($entries.Count -eq 0) {
    Write-Output 'Result: the hosts file has no entries in force.'
    exit 0
}
$names = @($entries | ForEach-Object { $_.Names }).Count
$entryWord = if ($entries.Count -eq 1) { 'entry' } else { 'entries' }
$nameWord = if ($names -eq 1) { 'name' } else { 'names' }
Write-Output ('Result: the hosts file has {0} {1} in force, for {2} {3}.' -f $entries.Count, $entryWord, $names, $nameWord)
exit 0
