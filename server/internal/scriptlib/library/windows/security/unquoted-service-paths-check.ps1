<#
.SYNOPSIS
Lists the services whose program path has a space and no quotes, and fails when there is one.

.DESCRIPTION
EasyRMM built-in script win.security.unquoted-service-paths-check. Read-only.
Windows reads an unquoted "C:\Program Files\Some App\service.exe" word by word and tries C:\Program.exe and
C:\Program Files\Some.exe first: whoever can put a file there has it started with the service's rights.
Services in the Windows folder are left out. Exit code 0: no such service. Exit code 1: at least one.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Limit-Text {
    param([string]$Text, [int]$Length)
    if ($Text.Length -le $Length) { return $Text }
    $Text.Substring(0, $Length - 3) + '...'
}

$windowsFolder = $env:SystemRoot.TrimEnd('\') + '\'
$services = @(Get-CimInstance -ClassName Win32_Service | Sort-Object -Property Name)

$rows = New-Object System.Collections.Generic.List[object]
foreach ($service in $services) {
    $command = ([string]$service.PathName).Trim()
    # A path in quotes is read as one piece: nothing to find.
    if (-not $command -or $command.StartsWith('"')) { continue }
    # As Windows reads it: variables filled in, and without the prefix some installers write before the drive.
    $command = [Environment]::ExpandEnvironmentVariables($command) -replace '^\\\?\?\\', ''
    # The program is what stands before the arguments: up to the first ".exe" that ends a word.
    $program = ''
    if ($command -match '^(?<program>.+?\.exe)(?:\s|$)') {
        $program = $Matches['program']
    } else {
        # No .exe to go by. If the first word is a file by itself, the rest are arguments; if not, the spaces are
        # part of the path.
        $first = $command.Split(' ')[0]
        $program = if (Test-Path -LiteralPath $first -PathType Leaf) { $first } else { $command }
    }
    if ($program -notmatch '\s') { continue }
    if ($program.StartsWith($windowsFolder, [StringComparison]::OrdinalIgnoreCase)) { continue }
    $rows.Add([pscustomobject]@{
            Service               = $service.Name
            Name                  = Limit-Text ([string]$service.DisplayName) 40
            Start                 = ([string]$service.StartMode).ToLower()
            'Runs as'             = [string]$service.StartName
            'Path as it is set'   = Limit-Text $command 90
            'Windows tries first' = Limit-Text ($program.Substring(0, $program.IndexOf(' ')) + '.exe') 50
        })
}

if ($rows.Count -eq 0) {
    Write-Output ('Result: no service has an unquoted path with a space ({0} services looked at, those in the Windows folder left out).' -f $services.Count)
    exit 0
}

Write-Output '== Services with an unquoted path that has a space =='
Write-Table @($rows | Select-Object -First 100)
if ($rows.Count -gt 100) { Write-Output ('... and {0} more.' -f ($rows.Count - 100)) }
Write-Output ''
Write-Output 'Why it matters: Windows reads such a path word by word and starts the first program it finds. Whoever can'
Write-Output 'put a file where it looks first has that file run with the service''s rights. The cure is the path in quotes'
Write-Output '(the value ImagePath of the service in the registry), or a newer version of the program that sets it right.'
Write-Output ''

# A disabled service is not started, so it is listed but does not count until somebody enables it.
$live = @($rows | Where-Object { $_.Start -ne 'disabled' })
$names = (@($live | Select-Object -First 8 | ForEach-Object { $_.Service }) -join ', ')
if ($live.Count -gt 8) { $names += ', and {0} more' -f ($live.Count - 8) }
if ($live.Count -eq 0) {
    Write-Output ('Result: the only services with an unquoted path that has a space are disabled ({0}), so none can be misused now.' -f $rows.Count)
    exit 0
}
$found = if ($live.Count -eq 1) { '1 service has' } else { '{0} services have' -f $live.Count }
Write-Output ('Result: {0} an unquoted path with a space: {1}.' -f $found, $names)
exit 1
