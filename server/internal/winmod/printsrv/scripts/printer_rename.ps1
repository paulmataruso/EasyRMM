Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Print
    $printer = [string]$p.printer
    $newName = [string]$p.newName
    $null = Get-PrinterOrStop $printer
    if ($newName -ieq $printer) { Stop-Result 'nothing_to_do' 'The printer already has this name.' }
    if ($null -ne (Get-Printer -Name $newName -ErrorAction SilentlyContinue)) {
        Stop-Result 'name_in_use' 'Another printer already has this name.'
    }
    Rename-Printer -Name $printer -NewName $newName
    Write-Result $true ([ordered]@{ count = 1 }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Renaming the printer failed: ' + $_.Exception.GetType().Name)
}
