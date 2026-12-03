<#
.SYNOPSIS
Checks the EasyRMM agent, its remote-access agent and its patching engine on this computer: services, versions, the start task and recent service failures.

.DESCRIPTION
EasyRMM built-in script win.logs.agent-health. Read-only.
Exit code 0: the EasyRMM agent's service runs and the scheduled task that starts it is in place.
Exit code 1: the service is not installed or not running, or the task is missing or disabled.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# The three services, by the names their installers give them, and the scheduled task that starts the agent's
# service when Windows gave up on a start (ADR-0084).
$parts = @(
    @{ Service = 'EasyRMMAgent'; What = 'EasyRMM agent' }
    @{ Service = 'EasyRMMMeshAgent'; What = 'Remote-access agent (MeshAgent)' }
    @{ Service = 'EasyPatchAgent'; What = 'Patching engine (EasyPatch agent)' }
)
$taskName = 'EasyRMM start EasyRMMAgent'
$days = 7
$cap = 2000

# The Service Control Manager's events about a service. At: the position of the service's name among the event's
# values. Other: the position of a second name. Error: the position of a Windows error code. Own: the position of
# an error code of the service's own. Nth: the position of the number of failures in a row. Wait: the position of
# the time waited, in milliseconds. Old and New: the positions of the startup type before and after a change, as
# Windows words them in the computer's language.
$known = @{
    7000 = @{ At = 0; Error = 1; What = 'did not start' }
    7001 = @{ At = 0; Other = 1; Error = 2; What = 'did not start: a service it depends on failed' }
    7003 = @{ At = 0; Other = 1; What = 'did not start: a service it depends on is missing' }
    7009 = @{ At = 1; Wait = 0; What = 'did not answer in time when it was started' }
    7011 = @{ At = 1; Wait = 0; What = 'did not answer a request in time' }
    7022 = @{ At = 0; What = 'hung while starting' }
    7023 = @{ At = 0; Error = 1; What = 'stopped with an error' }
    7024 = @{ At = 0; Own = 1; What = 'stopped with an error of its own' }
    7031 = @{ At = 0; Nth = 1; What = 'stopped unexpectedly; Windows took the recovery action' }
    7032 = @{ At = 1; Error = 2; What = 'stopped unexpectedly, and the recovery action failed' }
    7034 = @{ At = 0; Nth = 1; What = 'stopped unexpectedly' }
    7038 = @{ At = 0; Other = 1; Error = 2; What = 'could not sign in with its account' }
    7040 = @{ At = 0; Old = 1; New = 2; What = 'its startup type was changed' }
    7045 = @{ At = 0; What = 'the service was installed' }
}
# These two are changes, not failures.
$changes = 7040, 7045

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-10} {1}' -f ($Name + ':'), $Value)
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Invoke-Native {
    # Runs a program and waits for it no longer than the limit; a program that does not end is stopped.
    # Its output lines are returned, and $script:NativeExit is its exit code (-1 when it did not end in time).
    param([string]$File, [string[]]$Arguments, [int]$Seconds = 20)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $File
    $info.Arguments = (@($Arguments | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' ')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($info)
    $output = $process.StandardOutput.ReadToEndAsync()
    $null = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(1000 * $Seconds)) {
        try { $process.Kill() } catch { $null = $_ }
        $script:NativeExit = -1
        $process.Dispose()
        return @()
    }
    $process.WaitForExit()
    $script:NativeExit = $process.ExitCode
    $process.Dispose()
    @("$($output.Result)" -split "\r?\n")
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

function Get-Value {
    # The event's value at a position, as text; '' when there is none or it is not text or a number.
    param($Values, $Index)
    if ($null -eq $Index -or $Values.Count -le $Index) { return '' }
    $value = $Values[$Index]
    if ($value -is [string] -or $value -is [ValueType]) { return "$value".Trim() }
    ''
}

function Get-ProgramPath {
    # The program of a service's command line: "C:\Program Files\x\y.exe" run -> C:\Program Files\x\y.exe
    param([string]$CommandLine)
    $line = "$CommandLine".Trim()
    if ($line -match '^"([^"]+)"') { return $Matches[1] }
    if ($line -match '^(.+?\.exe)(\s|$)') { return $Matches[1] }
    $line
}

function Get-ProgramVersion {
    # The version a program file carries; '' when it carries none.
    param([string]$Path)
    $info = (Get-Item -LiteralPath $Path).VersionInfo
    # "1.13.7+commit" is version 1.13.7.
    $product = ("$($info.ProductVersion)" -split '\+')[0].Trim()
    if ($product -match '^\d') { return $product }
    "$($info.FileVersion)".Trim()
}

# Everything here is asked of the service manager, the registry and the Task Scheduler themselves, not of WMI: on a
# computer in trouble WMI may not answer, and that is the computer this check is for.
$problems = @()
$notes = @()
$rows = @()
$displayNames = @{}
$agentVersion = ''
foreach ($part in $parts) {
    $service = Get-Service -Name $part.Service -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        $rows += [pscustomobject]@{ Part = $part.What; Service = $part.Service; State = 'not installed'; Startup = ''; 'Running since' = ''; Version = ''; Program = '' }
        if ($part.Service -eq 'EasyRMMAgent') { $problems += 'the EasyRMM agent''s service is not installed' } else { $notes += '{0}: not installed' -f $part.What }
        continue
    }
    $settings = Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\{0}' -f $part.Service) -ErrorAction SilentlyContinue
    $displayNames[$part.Service] = "$($service.DisplayName)"
    $isRunning = ("$($service.Status)" -eq 'Running')
    $isDisabled = ("$($service.StartType)" -eq 'Disabled')
    $state = "$($service.Status)".ToLowerInvariant()
    $startup = switch ("$($service.StartType)") {
        'Automatic' { if ($null -ne $settings -and $settings.PSObject.Properties['DelayedAutostart'] -and $settings.DelayedAutostart -eq 1) { 'automatic (delayed)' } else { 'automatic' } }
        'Manual' { 'manual' }
        'Disabled' { 'DISABLED' }
        default { "$($service.StartType)".ToLowerInvariant() }
    }
    $commandLine = ''
    if ($null -ne $settings -and $settings.PSObject.Properties['ImagePath']) { $commandLine = "$($settings.ImagePath)" }
    $program = Get-ProgramPath $commandLine
    # Each of these services has a program of its own, so its oldest process is the service, and that process's
    # start is the service's.
    $since = ''
    if ($isRunning -and $program -ne '') {
        $processName = [IO.Path]::GetFileNameWithoutExtension($program)
        $started = @(Get-Process -Name $processName -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $program -and $null -ne $_.StartTime } | Sort-Object -Property StartTime)
        if ($started.Count -gt 0) { $since = Format-When $started[0].StartTime }
    }
    $version = ''
    if (Test-Path -LiteralPath $program -PathType Leaf) {
        $version = Get-ProgramVersion $program
        if ($version -eq '' -and $part.Service -eq 'EasyRMMAgent' -and (Split-Path -Leaf $program) -eq 'easyrmm-agent.exe') {
            # The agent's program carries no version resource; it says its version itself: "easyrmm-agent 1.2.3 (windows/amd64)".
            $said = Invoke-Native $program @('version')
            if ($script:NativeExit -eq 0 -and "$($said | Select-Object -First 1)" -match '^easyrmm-agent\s+(\S+)') { $version = $Matches[1] }
        }
        if ($version -eq '') { $version = 'unknown' }
    } else {
        $version = 'PROGRAM MISSING'
        $notes += '{0}: its program {1} is missing' -f $part.What, $program
    }
    if ($part.Service -eq 'EasyRMMAgent') { $agentVersion = $version }
    $rows += [pscustomobject]@{ Part = $part.What; Service = $part.Service; State = $state; Startup = $startup; 'Running since' = $since; Version = $version; Program = $program }

    if ($part.Service -eq 'EasyRMMAgent') {
        if (-not $isRunning) { $problems += 'the EasyRMM agent''s service is {0}' -f $state }
        if ($isDisabled) { $problems += 'the EasyRMM agent''s service is disabled' }
    } else {
        if ($isDisabled) {
            $notes += '{0}: disabled' -f $part.What
        } elseif (-not $isRunning) {
            $notes += '{0}: {1}' -f $part.What, $state
        }
    }
}

Write-Output '== Services =='
Write-Table $rows
Write-Output ''

Write-Output '== Start task =='
Write-Pair 'Task' $taskName
$task = $null
$asked = $false
try {
    $scheduler = New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    # The tasks of the scheduler's root folder, the hidden ones too (1): the start task is hidden.
    foreach ($candidate in $scheduler.GetFolder('\').GetTasks(1)) {
        if ($candidate.Name -eq $taskName) { $task = $candidate }
    }
    $asked = $true
} catch {
    Write-Pair 'State' ('the Task Scheduler did not answer: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    $problems += 'the Task Scheduler does not answer, so nothing starts the agent''s service when a start fails'
}
if ($asked) {
    if ($null -eq $task) {
        Write-Pair 'State' 'MISSING'
        $problems += 'the scheduled task that starts the agent''s service is missing'
    } else {
        # The scheduler's numbers for a task's state.
        $taskState = switch ([int]$task.State) {
            1 { 'disabled' }
            2 { 'queued' }
            3 { 'ready' }
            4 { 'running' }
            default { 'unknown' }
        }
        if (-not $task.Enabled) { $taskState = 'disabled' }
        Write-Pair 'State' $taskState
        if ($taskState -eq 'disabled') { $problems += 'the scheduled task that starts the agent''s service is disabled' }
        foreach ($action in $task.Definition.Actions) {
            # 0 is an action that runs a program.
            if ([int]$action.Type -eq 0) { Write-Pair 'Runs' ('{0} {1}' -f $action.Path, $action.Arguments).Trim() }
        }
        # What sc.exe answered the last time, or the scheduler's own codes for a task that has not run or runs now.
        $resultText = switch ([long]$task.LastTaskResult) {
            0 { 'it started the service' }
            1056 { 'the service was already running' }
            1058 { 'the service is disabled, so it was not started' }
            1060 { 'the service is not installed' }
            267009 { 'the task is running now' }
            267011 { 'the task has not run yet' }
            default { 'code {0}' -f $task.LastTaskResult }
        }
        $lastRun = 'never'
        if ($task.LastRunTime -is [datetime] -and $task.LastRunTime.Year -gt 2000) { $lastRun = Format-When $task.LastRunTime }
        Write-Pair 'Last run' ('{0}; {1}' -f $lastRun, $resultText)
        if ($task.NextRunTime -is [datetime] -and $task.NextRunTime.Year -gt 2000) { Write-Pair 'Next run' (Format-When $task.NextRunTime) }
    }
}
Write-Output ''

Write-Output ('== Service Control Manager events about these services, last {0} days ==' -f $days)
# An event names a service by its name or by its display name.
$names = @{}
foreach ($part in $parts) {
    $names[$part.Service] = $part
    if ($displayNames.ContainsKey($part.Service) -and $displayNames[$part.Service] -ne '') { $names[$displayNames[$part.Service]] = $part }
}
$since = (Get-Date).AddDays(-$days)
$sinceUtc = $since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z', [Globalization.CultureInfo]::InvariantCulture)
$idQuery = (@($known.Keys | Sort-Object) | ForEach-Object { 'EventID={0}' -f $_ }) -join ' or '
$xpath = "*[System[Provider[@Name='Service Control Manager'] and ($idQuery) and TimeCreated[@SystemTime>='$sinceUtc']]]"
$records = @(Read-EventLog -LogName 'System' -XPath $xpath -Max $cap)
$groups = [ordered]@{}
$failures = 0
foreach ($record in $records) {
    $id = [int]$record.Id
    $time = $record.TimeCreated
    $values = @($record.Properties | ForEach-Object { $_.Value })
    $record.Dispose()
    $entry = $known[$id]
    if ($null -eq $entry) { continue }
    # Most of these events carry the service's name as their last value, in bytes; all carry a name as text.
    $short = ''
    if ($values.Count -gt 0 -and $values[$values.Count - 1] -is [byte[]]) {
        $short = [Text.Encoding]::Unicode.GetString($values[$values.Count - 1]).Trim([char]0).Trim()
    }
    $named = Get-Value $values $entry.At
    $part = $null
    if ($short -ne '' -and $names.ContainsKey($short)) { $part = $names[$short] } elseif ($named -ne '' -and $names.ContainsKey($named)) { $part = $names[$named] }
    if ($null -eq $part) { continue }
    if ($changes -notcontains $id) { $failures++ }
    $key = '{0}|{1}' -f $part.Service, $id
    if ($groups.Contains($key)) {
        $groups[$key].Count++
        continue
    }
    # The records come newest first, so this one is the group's latest: its details are the ones shown.
    $details = @()
    $other = Get-Value $values $entry.Other
    if ($other -ne '') { $details += $other }
    $code = Get-Value $values $entry.Error
    if ($code -ne '') { $details += 'error ' + ($code -replace '^%%', '') }
    $own = Get-Value $values $entry.Own
    if ($own -ne '') { $details += 'its own error ' + ($own -replace '^%%', '') }
    $times = Get-Value $values $entry.Nth
    if ($times -ne '') { $details += 'failure number {0} in a row' -f $times }
    $wait = Get-Value $values $entry.Wait
    if ($wait -ne '') { $details += 'waited {0} ms' -f $wait }
    $old = Get-Value $values $entry.Old
    $new = Get-Value $values $entry.New
    if ($old -ne '' -and $new -ne '') { $details += 'from "{0}" to "{1}"' -f $old, $new }
    $groups[$key] = [pscustomobject]@{ Part = $part.What; What = $entry.What; Id = $id; Count = 1; Last = $time; Detail = ($details -join '; ') }
}
if ($groups.Count -eq 0) {
    Write-Output 'None.'
} else {
    $eventRows = @($groups.Values | Sort-Object -Property @{ Expression = 'Last'; Descending = $true } | ForEach-Object {
        [pscustomobject]@{ Part = $_.Part; 'What happened' = $_.What; Event = $_.Id; Count = $_.Count; Last = Format-When $_.Last; 'Latest detail' = $_.Detail }
    })
    Write-Table $eventRows
    if ($records.Count -ge $cap) { Write-Output ('Only the newest {0} events were read: there may be more.' -f $cap) }
}
Write-Output ''

$tail = ''
if ($notes.Count -gt 0) { $tail += ' Also: ' + ($notes -join '; ') + '.' }
$tail += ' Service failures in the last {0} days: {1}.' -f $days, $failures
if ($problems.Count -gt 0) {
    Write-Output ('Result: PROBLEM: ' + ($problems -join '; ') + '.' + $tail)
    exit 1
}
Write-Output ('Result: the EasyRMM agent {0} is running and the task that starts its service is in place.{1}' -f $agentVersion, $tail)
exit 0
