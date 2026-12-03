<#
.SYNOPSIS
Lists the enabled scheduled tasks whose last run failed, with the result code and what it means.

.DESCRIPTION
EasyRMM built-in script win.services.failed-tasks-check. Read-only.
Windows' own tasks (below \Microsoft\) are left out unless -IncludeMicrosoft is given: several of them fail on
a healthy computer. A task that is running, queued or has not run yet has not failed.
Exit code 0: no enabled task failed at its last run. Exit code 1: at least one did.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$IncludeMicrosoft
)

$ErrorActionPreference = 'Stop'

function Start-GiveUp {
    # A question to Windows' management service (WMI) or to the Task Scheduler has no time limit of its own, and
    # either can stop answering. A second thread waits for the script to be done asking, and ends the run with a
    # Result line when that takes too long. $script:Answered.Set() calls it off.
    param([int]$Seconds, [string]$Text)
    $script:Answered = New-Object -TypeName System.Threading.ManualResetEvent -ArgumentList $false
    $watch = [powershell]::Create()
    [void]$watch.AddScript({
            param($answered, $limit, $line)
            if (-not $answered.WaitOne(1000 * $limit)) {
                [Console]::Out.WriteLine($line)
                [Console]::Out.Flush()
                [Environment]::Exit(1)
            }
        }).AddArgument($script:Answered).AddArgument($Seconds).AddArgument($Text)
    [void]$watch.BeginInvoke()
    # Windows PowerShell does not end while that thread waits, once a CIM cmdlet has been used: it is called off
    # as the host exits. A dry run must not stop this registration, so the preference is off for it.
    $WhatIfPreference = $false
    Set-Variable -Name EasyRMMAnswered -Value $script:Answered -Scope Global
    [void](Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { [void](Get-Variable -Name EasyRMMAnswered -Scope Global -ValueOnly).Set() })
}
Start-GiveUp -Seconds 150 -Text 'the Task Scheduler did not answer within 150 seconds, so the tasks could not be checked. Look at the computer: the Task Scheduler may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# At most this many failed tasks are printed.
$limit = 100

# The codes are kept as text ("0x" and capital hexadecimal digits, as the result is printed): a number above
# 0x7FFFFFFF written in a script is a negative number to PowerShell, and would never match.

# Results that are not a failure, besides 0 and the Task Scheduler's own notes (0x41300 to 0x413FF: ready,
# running, has not run yet, queued and the like).
$fine = @{
    '0x420'      = 'the service it starts was already running'
    '0x40010004' = 'it was ended when its session ended'
    '0x800704DD' = 'it did not start because its user was not signed in'
}

# What the usual failure codes mean.
$meanings = @{
    '0x1'        = 'the program reported an error (exit code 1); often a wrong file name or argument'
    '0x2'        = 'the program or a file it needs was not found (exit code 2)'
    '0xFF'       = 'the program reported an error (exit code 255)'
    '0x80070002' = 'a file was not found'
    '0x80070003' = 'a folder was not found'
    '0x80070005' = 'access was denied'
    '0x8007010B' = 'the folder the task starts in does not exist'
    '0x800704C7' = 'the run was cancelled'
    '0x8007052E' = 'the user name or password of its account is wrong'
    '0x80070532' = 'the password of its account has expired'
    '0x80070569' = 'its account is not allowed to run tasks (log on as a batch job)'
    '0x800710E0' = 'Windows refused to start it: a condition of the task was not met, or its account may not'
    '0x80040154' = 'a component the task needs is not registered'
    '0x8004130F' = 'the credentials of its account are missing or damaged'
    '0x80041310' = 'its account could not be found'
    '0x8004131F' = 'it was already running'
    '0x80041323' = 'the Task Scheduler was too busy'
    '0x80041324' = 'a setting of the task kept it from running'
    '0x80041326' = 'the task is disabled'
    '0x80072EE7' = 'a server name could not be found'
    '0x80072EFE' = 'the connection to a server was cut'
    '0xC0000005' = 'the program crashed (access violation)'
    '0xC000013A' = 'the program was ended from outside (Ctrl+C or a closed console)'
    '0xC0000142' = 'the program could not start, often because Windows was shutting down'
}

function Get-Meaning {
    param([uint32]$Code)
    $hex = '0x{0:X}' -f $Code
    if ($meanings.ContainsKey($hex)) { return $meanings[$hex] }
    if ($Code -lt 65536) { return ('the program ended with exit code {0}' -f $Code) }
    if ($hex.Length -eq 10 -and $hex.StartsWith('0x8007')) { return ('Windows error {0}' -f ([long]$Code % 65536)) }
    'no usual meaning: look the code up'
}

try {
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
} catch {
    Write-Output ('Result: the Task Scheduler could not be asked: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

# Every task, the hidden ones too (1), folder by folder.
$tasks = New-Object 'System.Collections.Generic.List[object]'
$unreadable = 0
$folders = New-Object 'System.Collections.Generic.Queue[object]'
$folders.Enqueue($scheduler.GetFolder('\'))
while ($folders.Count -gt 0) {
    $folder = $folders.Dequeue()
    try {
        foreach ($task in $folder.GetTasks(1)) { $tasks.Add($task) }
        foreach ($sub in $folder.GetFolders(0)) { $folders.Enqueue($sub) }
    } catch {
        $unreadable++
    }
}

$enabled = 0
$running = 0
$never = 0
$excused = 0
$skippedMicrosoft = 0
$failed = @()
foreach ($task in $tasks) {
    try {
        $path = [string]$task.Path
        if (-not $IncludeMicrosoft -and $path.StartsWith('\Microsoft\', [StringComparison]::OrdinalIgnoreCase)) {
            $skippedMicrosoft++
            continue
        }
        if (-not $task.Enabled) { continue }
        $enabled++
        # The result is a signed number in the Task Scheduler's books; as an unsigned one it reads as the usual codes.
        $result = [long]$task.LastTaskResult
        if ($result -lt 0) { $result += 4294967296 }
        $code = [uint32]$result
        $lastRun = $task.LastRunTime
        # 4 is "running", 2 is "queued".
        if ($task.State -eq 4 -or $task.State -eq 2 -or $code -eq 0x41301 -or $code -eq 0x41325) { $running++; continue }
        if ($code -eq 0x41303 -or $lastRun.Year -lt 2000) { $never++; continue }
        if ($code -eq 0 -or ($code -ge 0x41300 -and $code -le 0x413FF)) { continue }
        if ($fine.ContainsKey(('0x{0:X}' -f $code))) { $excused++; continue }
        $nextRun = $task.NextRunTime
        $failed += [pscustomobject]@{
            Task       = $path
            'Last run' = $lastRun.ToString('yyyy-MM-dd HH:mm')
            Result     = '0x{0:X}' -f $code
            Meaning    = Get-Meaning -Code $code
            'Next run' = if ($nextRun.Year -lt 2000) { '' } else { $nextRun.ToString('yyyy-MM-dd HH:mm') }
        }
    } catch {
        $unreadable++
    }
}

$scope = if ($IncludeMicrosoft) { 'all tasks' } else { 'tasks outside \Microsoft\' }
Write-Output ('== Enabled scheduled tasks whose last run failed ({0}) ==' -f $scope)
if ($failed.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($failed | Sort-Object -Property Task | Select-Object -First $limit)
    if ($failed.Count -gt $limit) { Write-Output ('{0} more are not shown.' -f ($failed.Count - $limit)) }
}
Write-Output ''
Write-Output ('Enabled tasks looked at: {0}. Running or queued now: {1}. Not run yet: {2}. Ended in a way that is no failure: {3}.' -f $enabled, $running, $never, $excused)
if (-not $IncludeMicrosoft) { Write-Output ('Windows'' own tasks left out: {0}. -IncludeMicrosoft looks at them too.' -f $skippedMicrosoft) }
if ($unreadable -gt 0) { Write-Output ('Tasks or folders that could not be read: {0}.' -f $unreadable) }
Write-Output ''

if ($failed.Count -gt 0) {
    $names = @($failed | Sort-Object -Property Task | Select-Object -First 3 | ForEach-Object { $_.Task }) -join ', '
    $more = if ($failed.Count -gt 3) { ' and {0} more' -f ($failed.Count - 3) } else { '' }
    $verb = if ($failed.Count -eq 1) { 'task failed at its' } else { 'tasks failed at their' }
    Write-Output ('Result: {0} of {1} enabled {2} last run: {3}{4}.' -f $failed.Count, $enabled, $verb, $names, $more)
    exit 1
}
Write-Output ('Result: none of the {0} enabled tasks failed at its last run ({1}).' -f $enabled, $scope)
exit 0
