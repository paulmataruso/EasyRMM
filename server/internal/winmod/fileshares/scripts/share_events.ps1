Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
try {
    Assert-Smb
    $hours = 2
    $counts = [ordered]@{ '5142' = 0; '5143' = 0; '5144' = 0 }
    $log = Get-WinEvent -ListLog 'Security' -ErrorAction SilentlyContinue
    $available = ($null -ne $log -and [bool]$log.IsEnabled)
    if ($available) {
        $since = (Get-Date).AddHours(-$hours)
        foreach ($id in @(5142, 5143, 5144)) {
            try {
                $counts[[string]$id] = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = $id; StartTime = $since } -ErrorAction Stop).Count
            } catch {
                if ($_.Exception.Message -notmatch 'No events') { throw }
            }
        }
    }
    Write-Result $true ([ordered]@{ windowHours = $hours; available = $available; counts = $counts }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Counting the share events failed: ' + $_.Exception.GetType().Name)
}
