Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Print
    $printer = [string]$p.printer
    $null = Get-PrinterOrStop $printer
    $set = @{ PrinterName = $printer }
    $duplex = Get-Prop $p 'duplexingMode'
    if ($null -ne $duplex) { $set['DuplexingMode'] = [string]$duplex }
    $paper = Get-Prop $p 'paperSize'
    if ($null -ne $paper) { $set['PaperSize'] = [string]$paper }
    $color = Get-Prop $p 'color'
    if ($null -ne $color) { $set['Color'] = [bool]$color }
    if ($set.Count -eq 1) { Stop-Result 'nothing_to_do' 'No change was asked for.' }
    Set-PrintConfiguration @set
    Write-Result $true ([ordered]@{ count = 1 }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Changing the printer defaults failed: ' + $_.Exception.GetType().Name)
}
