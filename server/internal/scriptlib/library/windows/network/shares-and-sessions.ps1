<#
.SYNOPSIS
Lists the folders and printers this computer shares, who is connected to them and which files they have open.

.DESCRIPTION
EasyRMM built-in script win.network.shares-and-sessions. Read-only.
Exit code 0 always, unless Windows cannot be asked at all; a computer that shares nothing is not a failure.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-Duration {
    param([double]$Seconds)
    $span = [timespan]::FromSeconds($Seconds)
    if ($span.TotalDays -ge 1) { return '{0} d {1} h' -f [int][math]::Floor($span.TotalDays), $span.Hours }
    if ($span.TotalHours -ge 1) { return '{0} h {1} min' -f $span.Hours, $span.Minutes }
    if ($span.TotalMinutes -ge 1) { return '{0} min' -f $span.Minutes }
    '{0} s' -f $span.Seconds
}

$service = Get-Service -Name LanmanServer -ErrorAction SilentlyContinue
if (-not $service -or $service.Status -ne 'Running') {
    Write-Output 'Result: the Server service (LanmanServer) is not running, so this computer shares nothing.'
    exit 0
}

$shares = @(Get-SmbShare -ErrorAction SilentlyContinue | Sort-Object -Property @{ Expression = { [bool]$_.Special } }, Name)
$sessions = @(Get-SmbSession -ErrorAction SilentlyContinue | Sort-Object -Property ClientComputerName, ClientUserName)
$openFiles = @(Get-SmbOpenFile -ErrorAction SilentlyContinue | Sort-Object -Property ClientUserName, ClientComputerName, Path)

Write-Output '== Shares =='
$own = @($shares | Where-Object { -not $_.Special })
$administrative = @($shares | Where-Object { $_.Special })
if ($shares.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @($shares | ForEach-Object {
            $kind = if ($_.Special) { 'administrative' } elseif ("$($_.ShareType)" -eq 'PrintQueue') { 'printer' } elseif ($_.Name -like '*$') { 'folder (hidden)' } else { 'folder' }
            [pscustomobject]@{
                Name        = $_.Name
                Kind        = $kind
                Path        = $_.Path
                Description = $_.Description
                'Users now' = $_.CurrentUsers
            }
        })
    Write-Table $rows
    Write-Output ''
    Write-Output 'Administrative shares are the ones Windows makes by itself (C$, ADMIN$, IPC$); only administrators can use them.'
}
Write-Output ''

Write-Output '== Who is connected =='
if ($sessions.Count -eq 0) {
    Write-Output 'Nobody.'
} else {
    $now = Get-Date
    $rows = @($sessions | ForEach-Object {
            [pscustomobject]@{
                Computer     = $_.ClientComputerName
                User         = $_.ClientUserName
                Since        = $now.AddSeconds(-1 * [double]$_.SecondsExists).ToString('yyyy-MM-dd HH:mm')
                Idle         = Format-Duration $_.SecondsIdle
                'Open files' = $_.NumOpens
            }
        })
    Write-Table $rows
}
Write-Output ''

Write-Output '== Open files =='
$most = 50
if ($openFiles.Count -eq 0) {
    Write-Output 'None.'
} else {
    $shown = @($openFiles | Select-Object -First $most)
    foreach ($group in @($shown | Group-Object -Property ClientUserName, ClientComputerName)) {
        $first = $group.Group[0]
        Write-Output ('{0} from {1}:' -f $first.ClientUserName, $first.ClientComputerName)
        foreach ($file in $group.Group) {
            # A file below a share has a path; a named pipe or the share's root has only the relative one.
            $path = if ($file.Path) { $file.Path } else { $file.ShareRelativePath }
            Write-Output ('  {0}' -f $path)
        }
    }
    if ($openFiles.Count -gt $most) { Write-Output ('... and {0} more open files.' -f ($openFiles.Count - $most)) }
}
Write-Output ''

$clients = @($sessions | ForEach-Object { $_.ClientComputerName } | Sort-Object -Unique)
$sharedText = if ($own.Count -eq 1) { '1 share' } else { '{0} shares' -f $own.Count }
$connectedText = if ($clients.Count -eq 0) { 'nobody is connected' } elseif ($clients.Count -eq 1) { '1 computer is connected' } else { '{0} computers are connected' -f $clients.Count }
$openText = if ($openFiles.Count -eq 1) { '1 file is open' } else { '{0} files are open' -f $openFiles.Count }
Write-Output ('Result: {0} besides the {1} administrative ones; {2}; {3}.' -f $sharedText, $administrative.Count, $connectedText, $openText)
exit 0
