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
    if ($null -ne $o -and $null -ne $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}
function Get-Utc($t) {
    if ($null -eq $t) { return $null }
    $d = [datetime]$t
    # AD FS writes 1 January 1900 for "never".
    if ($d.Year -le 1900) { return $null }
    return $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}
function Get-Cut($text, $max) {
    $s = [string]$text
    if ($s.Length -gt $max) { return $s.Substring(0, $max) }
    return $s
}

try {
    if (-not (Get-Module -ListAvailable -Name ADFS)) {
        Write-Result $false $null 'module_missing' 'The ADFS PowerShell module is not installed on this computer.'
        exit 0
    }
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable @{ LogName = 'AD FS/Admin'; Level = 1, 2, 3 } -MaxEvents 30)
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
    }
    $levels = @{ 1 = 'critical'; 2 = 'error'; 3 = 'warning' }
    $events = @($found | ForEach-Object {
            # A database error can quote a connection string: its password never leaves the computer.
            $message = [string]$_.Message -replace '(?i)\b(password|pwd)\s*=\s*("[^"]*"|''[^'']*''|[^;\r\n]*)', '$1=***'
            [ordered]@{ time = (Get-Utc $_.TimeCreated); id = [int]$_.Id; level = $levels[[int]$_.Level]; message = (Get-Cut $message 800) }
        })
    Write-Result $true ([ordered]@{ events = $events }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the AD FS event log failed: ' + $_.Exception.GetType().Name)
}
