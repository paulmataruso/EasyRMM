Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1

function Write-Result($ok, $data, $code, $message) {
    $r = [ordered]@{ ok = $ok; version = $version; data = $data; error = $null }
    if (-not $ok) { $r.error = [ordered]@{ code = $code; message = $message } }
    [Console]::Out.WriteLine('EASYRMM-WINMOD-RESULT-V1 ' + (ConvertTo-Json -InputObject $r -Compress -Depth 8))
}
function Get-Prop($o, $name) {
    if ($null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-ServiceState([string]$name) {
    $s = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($null -eq $s) { return 'absent' }
    return ([string]$s.Status).ToLowerInvariant()
}
function Get-NextOffset($fx_off, $fx_count, $fx_total) {
    if ($fx_off + $fx_count -lt $fx_total) { return $fx_off + $fx_count }
    return $null
}
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    return ([datetime]$t).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

try {
    $hours = 2
    $counts = [ordered]@{ '513' = 0; '537' = 0 }
    $log = Get-WinEvent -ListLog 'Microsoft-Windows-DNSServer/Audit' -ErrorAction SilentlyContinue
    $available = ($null -ne $log -and [bool]$log.IsEnabled)
    if ($available) {
        $since = (Get-Date).AddHours(-$hours)
        foreach ($id in @(513, 537)) {
            try {
                $counts[[string]$id] = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-DNSServer/Audit'; Id = $id; StartTime = $since } -ErrorAction Stop).Count
            } catch {
                if ($_.Exception.Message -notmatch 'No events') { throw }
            }
        }
    }
    Write-Result $true ([ordered]@{ windowHours = $hours; available = $available; counts = $counts }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Counting the DNS audit events failed: ' + $_.Exception.GetType().Name)
}
