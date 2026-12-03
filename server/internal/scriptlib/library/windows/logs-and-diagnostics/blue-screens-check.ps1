<#
.SYNOPSIS
Lists the stop errors (blue screens), power losses and unexpected shutdowns of the last days, and the crash dump files on disk.

.DESCRIPTION
EasyRMM built-in script win.logs.blue-screens-check. Read-only.
Exit code 0: nothing of the kind in the period. Exit code 1: at least one stop error, restart without a clean
shutdown or unexpected shutdown was logged in the period, or a crash dump was written in it.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$Days = 30
)

$ErrorActionPreference = 'Stop'

# The most events read, and the most dump files listed.
$cap = 500
$maxDumps = 20

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Read-EventLog {
    # The newest events of a log that match an XPath query, newest first, without formatting their messages.
    # A log that does not exist gives nothing.
    param([string]$LogName, [string]$XPath, [int]$Max)
    $found = New-Object System.Collections.Generic.List[object]
    $query = New-Object System.Diagnostics.Eventing.Reader.EventLogQuery($LogName, [System.Diagnostics.Eventing.Reader.PathType]::LogName, $XPath)
    $query.ReverseDirection = $true
    try {
        $reader = New-Object System.Diagnostics.Eventing.Reader.EventLogReader($query)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        if ($cause -is [System.Diagnostics.Eventing.Reader.EventLogNotFoundException]) { return $found }
        throw
    }
    try {
        while ($found.Count -lt $Max) {
            $record = $reader.ReadEvent()
            if ($null -eq $record) { break }
            $found.Add($record)
        }
    } finally {
        $reader.Dispose()
    }
    $found
}

function Get-EventData {
    # The event's named values, by name.
    param($Record)
    $data = @{}
    $xml = [xml]$Record.ToXml()
    foreach ($node in $xml.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
        $name = $node.GetAttribute('Name')
        if ($name) { $data[$name] = $node.InnerText }
    }
    $data
}

# The stop codes seen most often.
$stopCodes = @{
    '0x0000000A' = 'IRQL_NOT_LESS_OR_EQUAL'
    '0x00000019' = 'BAD_POOL_HEADER'
    '0x0000001A' = 'MEMORY_MANAGEMENT'
    '0x0000001E' = 'KMODE_EXCEPTION_NOT_HANDLED'
    '0x00000024' = 'NTFS_FILE_SYSTEM'
    '0x0000003B' = 'SYSTEM_SERVICE_EXCEPTION'
    '0x00000050' = 'PAGE_FAULT_IN_NONPAGED_AREA'
    '0x0000007A' = 'KERNEL_DATA_INPAGE_ERROR'
    '0x0000007B' = 'INACCESSIBLE_BOOT_DEVICE'
    '0x0000007E' = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED'
    '0x0000007F' = 'UNEXPECTED_KERNEL_MODE_TRAP'
    '0x0000009F' = 'DRIVER_POWER_STATE_FAILURE'
    '0x000000A0' = 'INTERNAL_POWER_ERROR'
    '0x000000C2' = 'BAD_POOL_CALLER'
    '0x000000C5' = 'DRIVER_CORRUPTED_EXPOOL'
    '0x000000D1' = 'DRIVER_IRQL_NOT_LESS_OR_EQUAL'
    '0x000000E2' = 'MANUALLY_INITIATED_CRASH'
    '0x000000EF' = 'CRITICAL_PROCESS_DIED'
    '0x000000F4' = 'CRITICAL_OBJECT_TERMINATION'
    '0x00000101' = 'CLOCK_WATCHDOG_TIMEOUT'
    '0x00000109' = 'CRITICAL_STRUCTURE_CORRUPTION'
    '0x00000116' = 'VIDEO_TDR_FAILURE'
    '0x00000119' = 'VIDEO_SCHEDULER_INTERNAL_ERROR'
    '0x00000124' = 'WHEA_UNCORRECTABLE_ERROR'
    '0x00000133' = 'DPC_WATCHDOG_VIOLATION'
    '0x00000139' = 'KERNEL_SECURITY_CHECK_FAILURE'
    '0x0000013A' = 'KERNEL_MODE_HEAP_CORRUPTION'
    '0x00000154' = 'UNEXPECTED_STORE_EXCEPTION'
    '0x1000007E' = 'SYSTEM_THREAD_EXCEPTION_NOT_HANDLED_M'
    '0x1000008E' = 'KERNEL_MODE_EXCEPTION_NOT_HANDLED_M'
    '0xC000021A' = 'WINLOGON_FATAL_ERROR'
}

function Format-StopCode {
    param([long]$Code)
    $text = '0x{0:X8}' -f $Code
    if ($stopCodes.ContainsKey($text)) { return '{0} {1}' -f $text, $stopCodes[$text] }
    $text
}

$since = (Get-Date).AddDays(-$Days)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
# 1001 of Windows Error Reporting (BugCheck on older systems): the computer restarted after a stop error.
# 41 of Kernel-Power: the computer restarted without shutting down cleanly first.
# 6008 of EventLog: at start-up, Windows found that the previous shutdown was unexpected.
$stop = "(Provider[@Name='Microsoft-Windows-WER-SystemErrorReporting' or @Name='BugCheck'] and EventID=1001)"
$power = "(Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=41)"
$unexpected = "(Provider[@Name='EventLog'] and EventID=6008)"
$xpath = "*[System[($stop or $power or $unexpected) and TimeCreated[@SystemTime>='$sinceUtc']]]"
$records = @(Read-EventLog -LogName 'System' -XPath $xpath -Max $cap)

$stops = 0
$unclean = 0
$shutdowns = 0
$rows = @()
foreach ($record in $records) {
    $what = ''
    $detail = ''
    if ($record.Id -eq 1001) {
        $stops++
        $what = 'Stop error (blue screen)'
        $text = ''
        if ($record.Properties.Count -gt 0) { $text = "$($record.Properties[0].Value)" }
        if ($text -match '^\s*0x([0-9a-fA-F]{1,8})\b') { $detail = Format-StopCode ([Convert]::ToInt64($Matches[1], 16)) } else { $detail = 'stop code not recorded' }
        if ($record.Properties.Count -gt 1 -and "$($record.Properties[1].Value)".Trim()) { $detail += '; dump: ' + "$($record.Properties[1].Value)".Trim() }
    } elseif ($record.Id -eq 41) {
        $unclean++
        $what = 'Restart without a clean shutdown'
        $data = Get-EventData $record
        $code = 0L
        $pressed = 0L
        if ($data.ContainsKey('BugcheckCode')) { [void][long]::TryParse($data['BugcheckCode'], [ref]$code) }
        if ($data.ContainsKey('PowerButtonTimestamp')) { [void][long]::TryParse($data['PowerButtonTimestamp'], [ref]$pressed) }
        if ($code -ne 0) {
            $detail = 'after a stop error ' + (Format-StopCode $code)
        } elseif ($pressed -ne 0) {
            $detail = 'the power button was held down'
        } else {
            $detail = 'no stop code: power was lost, the computer was reset, or it froze'
        }
    } else {
        $shutdowns++
        $what = 'Unexpected shutdown, found at this start-up'
    }
    $rows += [pscustomobject]@{ Time = Format-When $record.TimeCreated; What = $what; Event = ('{0} {1}' -f $record.ProviderName, $record.Id); Detail = $detail }
    $record.Dispose()
}

Write-Output ('== Stop errors and unexpected shutdowns in the last {0} days ==' -f $Days)
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table $rows
    Write-Output 'One incident is usually logged by more than one of these events.'
    if ($records.Count -ge $cap) { Write-Output ('Only the newest {0} events were read: there are more.' -f $cap) }
}
Write-Output ''

Write-Output '== Crash dumps =='
$control = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl' -ErrorAction SilentlyContinue
$kinds = @{ 0 = 'none'; 1 = 'complete memory dump'; 2 = 'kernel memory dump'; 3 = 'small memory dump'; 7 = 'automatic memory dump' }
$kind = 'unknown'
$dumpFile = Join-Path $env:SystemRoot 'MEMORY.DMP'
$miniDir = Join-Path $env:SystemRoot 'Minidump'
$restarts = 'unknown'
if ($null -ne $control) {
    if ($null -ne $control.CrashDumpEnabled) {
        $kind = 'setting ' + $control.CrashDumpEnabled
        if ($kinds.ContainsKey([int]$control.CrashDumpEnabled)) { $kind = $kinds[[int]$control.CrashDumpEnabled] }
    }
    if ($control.DumpFile) { $dumpFile = [Environment]::ExpandEnvironmentVariables($control.DumpFile) }
    if ($control.MinidumpDir) { $miniDir = [Environment]::ExpandEnvironmentVariables($control.MinidumpDir) }
    if ($null -ne $control.AutoReboot) { $restarts = if ($control.AutoReboot -eq 1) { 'yes' } else { 'no' } }
}
Write-Output ('Written on a stop error:  {0}' -f $kind)
Write-Output ('Restarts by itself after: {0}' -f $restarts)

# The memory dump of the last stop error, and the small dumps Windows keeps of each one.
$dumps = @()
if (Test-Path -LiteralPath $dumpFile -PathType Leaf) { $dumps += Get-Item -LiteralPath $dumpFile -Force }
if (Test-Path -LiteralPath $miniDir -PathType Container) {
    $dumps += @(Get-ChildItem -LiteralPath $miniDir -Filter '*.dmp' -File -Force -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTime -Descending)
}
$fresh = @($dumps | Where-Object { $_.LastWriteTime -ge $since })
if ($dumps.Count -eq 0) {
    Write-Output ('No dump file at {0} or in {1}.' -f $dumpFile, $miniDir)
} else {
    $dumpRows = @($dumps | Select-Object -First $maxDumps | ForEach-Object {
        [pscustomobject]@{
            File            = $_.FullName
            Written         = Format-When $_.LastWriteTime
            'Size MB'       = [math]::Round($_.Length / 1MB, 1)
            'In the period' = if ($_.LastWriteTime -ge $since) { 'yes' } else { 'no' }
        }
    })
    Write-Table $dumpRows
    if ($dumps.Count -gt $maxDumps) { Write-Output ('... and {0} older dump files.' -f ($dumps.Count - $maxDumps)) }
}
Write-Output ''

if ($rows.Count -eq 0 -and $fresh.Count -eq 0) {
    Write-Output ('Result: no stop error, unclean restart or unexpected shutdown in the last {0} days.' -f $Days)
    exit 0
}
$result = 'Result: in the last {0} days: stop errors logged: {1}, restarts without a clean shutdown: {2}, unexpected shutdowns found at start-up: {3}, crash dumps written: {4}.' -f $Days, $stops, $unclean, $shutdowns, $fresh.Count
Write-Output $result
exit 1
