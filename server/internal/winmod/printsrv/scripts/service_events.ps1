Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Print
    $hours = 2
    $counts = [ordered]@{ '808' = 0; '316' = 0 }
    $log = Get-WinEvent -ListLog 'Microsoft-Windows-PrintService/Admin' -ErrorAction SilentlyContinue
    $available = ($null -ne $log -and [bool]$log.IsEnabled)
    if ($available) {
        $since = (Get-Date).AddHours(-$hours)
        foreach ($id in @(808, 316)) {
            try {
                $counts[[string]$id] = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-PrintService/Admin'; Id = $id; StartTime = $since } -ErrorAction Stop).Count
            } catch {
                if ($_.Exception.Message -notmatch 'No events') { throw }
            }
        }
    }
    Write-Result $true ([ordered]@{ windowHours = $hours; available = $available; counts = $counts }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Counting the print service events failed: ' + $_.Exception.GetType().Name)
}
