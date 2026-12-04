Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$p = [Console]::In.ReadToEnd() | ConvertFrom-Json
$version = 1
#@library common
# The backup events of the last seven days: Windows Server Backup's own log (4 success, 5 and 19 failure, 49 target not
# found; to confirm on a real run, ADR-0077 section 6) and File History's engine and core logs (errors only). It returns
# when, what and the error code, never an event's text: that holds paths and user names. It reads on a server and on a desktop.
$days = 7
$keep = 50
function Read-Events($log, $filter, $product) {
    $out = @()
    $info = Get-WinEvent -ListLog $log -ErrorAction SilentlyContinue
    if ($null -eq $info -or -not [bool]$info.IsEnabled) { return [ordered]@{ available = $false; events = @() } }
    $filter['LogName'] = $log
    $filter['StartTime'] = (Get-Date).AddDays(-$days)
    $found = @()
    try {
        $found = @(Get-WinEvent -FilterHashtable $filter -MaxEvents $keep -ErrorAction Stop)
    } catch {
        if ($_.Exception.Message -notmatch 'No events') { throw }
    }
    foreach ($e in $found) {
        $hr = $null
        try {
            $xml = [xml]$e.ToXml()
            foreach ($d in @($xml.Event.EventData.Data)) {
                if ($null -ne $d -and $null -ne $d.PSObject.Properties['Name'] -and [string]$d.Name -match '(?i)error|hresult') {
                    $t = [string]$d.'#text'
                    if ($t -match '^0x[0-9A-Fa-f]{1,8}$') { $hr = [int64][Convert]::ToUInt32($t.Substring(2), 16); break }
                    if ($t -match '^[0-9]{1,10}$') { $hr = [int64]$t; break }
                }
            }
        } catch { $hr = $null }
        $lvl = 4
        if ($null -ne $e.Level) { $lvl = [int]$e.Level }
        $out += [ordered]@{ product = $product; id = [int]$e.Id; at = $e.TimeCreated.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); level = $lvl; hresult = $hr }
    }
    return [ordered]@{ available = $true; events = @($out) }
}
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $wsb = Read-Events 'Microsoft-Windows-Backup' @{ Id = @(4, 5, 19, 49) } 'wsb'
    $fhEngine = Read-Events 'Microsoft-Windows-FileHistory-Engine/BackupLog' @{ Level = @(1, 2) } 'file_history'
    $fhCore = Read-Events 'Microsoft-Windows-FileHistory-Core/WHC' @{ Level = @(1, 2) } 'file_history'
    $all = @($wsb.events) + @($fhEngine.events) + @($fhCore.events)
    $sorted = @($all | Sort-Object { $_.at } -Descending | Select-Object -First ($keep * 2))
    Write-Result $true ([ordered]@{
        workstation = ([int]$os.ProductType -eq 1)
        windowDays = $days
        wsbAvailable = [bool]$wsb.available
        fileHistoryAvailable = ([bool]$fhEngine.available -or [bool]$fhCore.available)
        events = $sorted
    }) $null $null
} catch {
    Write-Result $false $null 'command_failed' ('Reading the backup events failed: ' + $_.Exception.GetType().Name)
}
