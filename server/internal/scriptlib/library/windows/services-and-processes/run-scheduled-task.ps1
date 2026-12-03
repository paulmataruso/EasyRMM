<#
.SYNOPSIS
Runs a scheduled task now, whatever its schedule, and says whether it started and how it ended.

.DESCRIPTION
EasyRMM built-in script win.services.run-scheduled-task. Changes the computer: the task is started once, as its
own account and with its own settings; what happens then is whatever the task does. The task itself and its
schedule are not changed. With -WhatIf it only says what it would do.
Exit code 0: the task was started (or runs already, or would be started). Exit code 1: there is no such task,
more than one of the name, it is disabled, Windows did not start it, or it ended at once with a failure.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 400)]
    [string]$TaskName = ''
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
Start-GiveUp -Seconds 100 -Text 'the Task Scheduler did not answer within 100 seconds, so it is not known whether the task was started. Look at the computer: the Task Scheduler may have stopped responding.'

# How long the script watches the task after starting it. A task that takes longer runs on by itself.
$watchSeconds = 20

function Get-Code {
    # A task's last result as it is usually written: 0x and capital hexadecimal digits.
    param($Task)
    $result = [long]$Task.LastTaskResult
    if ($result -lt 0) { $result += 4294967296 }
    '0x{0:X}' -f $result
}

$TaskName = $TaskName.Trim()
if (-not $TaskName) {
    Write-Output 'Result: no task was named. Give -TaskName and the task''s name, or its full path such as \Folder\Name.'
    exit 1
}
if ($TaskName -match '[/:*?"<>|]') {
    Write-Output ('Result: "{0}" is not a task name: a name has none of / : * ? " < > |. Nothing was started.' -f $TaskName)
    exit 1
}

try {
    $scheduler = New-Object -ComObject Schedule.Service
    $scheduler.Connect()
} catch {
    Write-Output ('Result: the Task Scheduler could not be asked: {0}' -f $_.Exception.Message.Trim())
    exit 1
}

# Every task, the hidden ones too (1), folder by folder. The name is compared as it is: nothing is a wildcard.
$found = @()
$folders = New-Object 'System.Collections.Generic.Queue[object]'
$folders.Enqueue($scheduler.GetFolder('\'))
while ($folders.Count -gt 0) {
    $folder = $folders.Dequeue()
    try {
        foreach ($task in $folder.GetTasks(1)) {
            if ($TaskName.StartsWith('\')) {
                if ([string]$task.Path -eq $TaskName) { $found += $task }
            } elseif ([string]$task.Name -eq $TaskName) {
                $found += $task
            }
        }
        foreach ($sub in $folder.GetFolders(0)) { $folders.Enqueue($sub) }
    } catch {
        # A folder that cannot be read holds no task this script could run.
        continue
    }
}

if ($found.Count -eq 0) {
    Write-Output ('Result: this computer has no scheduled task "{0}". Nothing was started.' -f $TaskName)
    exit 1
}
if ($found.Count -gt 1) {
    Write-Output ('{0} tasks have the name "{1}":' -f $found.Count, $TaskName)
    $found | ForEach-Object { Write-Output ('  {0}' -f $_.Path) }
    Write-Output ''
    Write-Output ('Result: {0} tasks have the name "{1}". Give the full path of the one that is meant. Nothing was started.' -f $found.Count, $TaskName)
    exit 1
}

$task = $found[0]
$path = [string]$task.Path
$states = @{ 0 = 'unknown'; 1 = 'disabled'; 2 = 'queued'; 3 = 'ready'; 4 = 'running' }
$lastBefore = $task.LastRunTime
Write-Output ('Task:        {0}' -f $path)
Write-Output ('State:       {0}' -f $states[[int]$task.State])
Write-Output ('Last run:    {0}' -f $(if ($lastBefore.Year -lt 2000) { 'never' } else { '{0}, result {1}' -f $lastBefore.ToString('yyyy-MM-dd HH:mm:ss'), (Get-Code $task) }))
Write-Output ''

if (-not $task.Enabled) {
    Write-Output ('Result: the task {0} is disabled, so Windows will not run it. Nothing was started.' -f $path)
    exit 1
}
if ([int]$task.State -eq 4) {
    Write-Output ('Result: the task {0} is running already. Nothing was started.' -f $path)
    exit 0
}
if ([int]$task.State -eq 2) {
    Write-Output ('Result: the task {0} is queued already: Windows starts it when the task''s conditions (such as an idle computer, mains power or a network) allow. Nothing was started.' -f $path)
    exit 0
}

if (-not $PSCmdlet.ShouldProcess($path, 'run now')) {
    Write-Output ('Result: nothing was changed (dry run). The task {0} would be started.' -f $path)
    exit 0
}

$asked = Get-Date
try {
    [void]$task.Run($null)
} catch {
    Write-Output ('Result: Windows did not start the task {0}: {1}' -f $path, $_.Exception.Message.Trim())
    exit 1
}

# Watch it for a little while: it runs, or it has run and left a new last run time.
$deadline = (Get-Date).AddSeconds($watchSeconds)
$sawRunning = $false
$ended = $false
do {
    Start-Sleep -Milliseconds 700
    $now = $scheduler.GetFolder('\').GetTask($path)
    $state = [int]$now.State
    if ($state -eq 4) {
        $sawRunning = $true
    } elseif ($state -ne 2 -and $now.LastRunTime -gt $lastBefore -and $now.LastRunTime -ge $asked.AddSeconds(-2) -and (Get-Code $now) -ne '0x41301') {
        # Neither running (4) nor queued (2) any more, and with a new last run time: this run is over. While a
        # task is queued, its last result is still that of the run before.
        $ended = $true
    }
} while (-not $ended -and (Get-Date) -lt $deadline)

Write-Output ('State now:   {0}' -f $states[[int]$now.State])
if ($ended) {
    $code = Get-Code $now
    Write-Output ('Last run:    {0}, result {1}' -f $now.LastRunTime.ToString('yyyy-MM-dd HH:mm:ss'), $code)
    Write-Output ''
    # 0x420 is what a task that starts a service ends with when the service runs already.
    if ($code -eq '0x0' -or $code -eq '0x420') {
        Write-Output ('Result: the task {0} was started and has ended without a failure (result {1}).' -f $path, $code)
        exit 0
    }
    Write-Output ('Result: the task {0} was started and ended at once with the result {1}, which is a failure. "Scheduled tasks that failed" says what the usual codes mean.' -f $path, $code)
    exit 1
}
Write-Output ''
if ($sawRunning) {
    Write-Output ('Result: the task {0} was started and is running. It goes on by itself; its result shows in the task''s last run.' -f $path)
    exit 0
}
if ([int]$now.State -eq 2) {
    Write-Output ('Result: the task {0} was asked to run and Windows has queued it: it starts when the task''s conditions (such as an idle computer, mains power or a network) allow.' -f $path)
    exit 0
}
Write-Output ('Result: Windows took the request, but the task {0} has not started within {1} seconds. A condition of the task may hold it back.' -f $path, $watchSeconds)
exit 1
