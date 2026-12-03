<#
.SYNOPSIS
Lists the scheduled tasks: state, the account each runs as, last run and its result, next run, and the program it starts.

.DESCRIPTION
EasyRMM built-in script win.system.scheduled-tasks. Read-only.
Lists the tasks outside \Microsoft\, which are the ones a person or a program added; with -IncludeMicrosoft also
Windows' own. Of an action it shows the program and whether it has arguments, never the arguments themselves:
they can hold passwords.
Exit code 0 always, unless the Task Scheduler cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$IncludeMicrosoft
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    # Wider than elsewhere: a task's path and its program must not be cut off.
    ($Rows | Format-Table -AutoSize | Out-String -Width 400).Trim() -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function ConvertTo-Ascii {
    param([string]$Text)
    $Text -replace '[^\x20-\x7E]', '?'
}

function Format-When {
    param($Time)
    # The Task Scheduler gives a date in 1899 or 1999 for "never".
    if ($Time -is [datetime] -and $Time.Year -gt 2000) { return $Time.ToString('yyyy-MM-dd HH:mm') }
    '-'
}

# An account may be written as a security identifier; show its name. Each is looked up once.
$accountNames = @{}
function Resolve-Account {
    param([string]$Id)
    if ($Id -notmatch '^S-1-\d+(-\d+)+$') { return $Id }
    if (-not $accountNames.ContainsKey($Id)) {
        try {
            $accountNames[$Id] = ([System.Security.Principal.SecurityIdentifier]$Id).Translate([System.Security.Principal.NTAccount]).Value
        } catch {
            # A deleted account, or one of a domain that cannot be asked now.
            $accountNames[$Id] = $Id + ' (no name found)'
        }
    }
    $accountNames[$Id]
}

$states = @{ 0 = 'unknown'; 1 = 'disabled'; 2 = 'queued'; 3 = 'ready'; 4 = 'running' }
# Results that are the Task Scheduler's own remarks and not what a program returned. The last one is no good news:
# the run was ended before it finished (by a person, a time limit or a shutdown).
$remarks = @{ 0x41300 = 'ready'; 0x41301 = 'running'; 0x41302 = 'disabled'; 0x41303 = 'has not run'; 0x41325 = 'queued'; 0x41306 = 'was ended early' }
$harmless = 0x41300, 0x41301, 0x41302, 0x41303, 0x41325

$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()

# Every folder, without \Microsoft unless it was asked for. 1 asks for hidden tasks too.
$found = New-Object System.Collections.Generic.List[object]
$unread = @()
$folders = New-Object System.Collections.Generic.Queue[object]
$folders.Enqueue($scheduler.GetFolder('\'))
while ($folders.Count -gt 0) {
    $folder = $folders.Dequeue()
    try {
        foreach ($task in $folder.GetTasks(1)) { $found.Add($task) }
        foreach ($sub in $folder.GetFolders(0)) {
            if (-not $IncludeMicrosoft -and $sub.Path -eq '\Microsoft') { continue }
            $folders.Enqueue($sub)
        }
    } catch {
        $unread += ConvertTo-Ascii $folder.Path
    }
}

$rows = @($found | ForEach-Object {
        $task = $_
        $runsAs = ''
        $programs = @()
        $arguments = 'no'
        try {
            $definition = $task.Definition
            $principal = $definition.Principal
            if ($principal.GroupId) { $runsAs = 'group ' + (Resolve-Account "$($principal.GroupId)") }
            elseif ($principal.UserId) { $runsAs = Resolve-Account "$($principal.UserId)" }
            foreach ($action in $definition.Actions) {
                switch ([int]$action.Type) {
                    0 {
                        $programs += "$($action.Path)".Trim()
                        if ("$($action.Arguments)".Trim()) { $arguments = 'yes' }
                    }
                    5 { $programs += 'COM class ' + $action.ClassId }
                    6 { $programs += '(sends an e-mail)' }
                    7 { $programs += '(shows a message)' }
                    default { $programs += '(action of type {0})' -f $action.Type }
                }
            }
        } catch {
            $programs = @('(the task''s definition cannot be read)')
        }
        $program = ConvertTo-Ascii ($programs -join '; ')
        if ($program.Length -gt 150) { $program = $program.Substring(0, 150) + ' ...' }
        $code = [int]$task.LastTaskResult
        $result = '0x{0:X}' -f $code
        if ($remarks.ContainsKey($code)) { $result += ' ({0})' -f $remarks[$code] }
        $state = [int]$task.State
        [pscustomobject]@{
            Task        = ConvertTo-Ascii $task.Path
            State       = if ($states.ContainsKey($state)) { $states[$state] } else { 'state {0}' -f $state }
            'Runs as'   = ConvertTo-Ascii $runsAs
            'Last run'  = Format-When $task.LastRunTime
            Result      = $result
            'Next run'  = Format-When $task.NextRunTime
            Program     = $program
            Arguments   = $arguments
            ResultCode  = $code
        }
    } | Sort-Object -Property Task)

$scope = if ($IncludeMicrosoft) { 'Windows'' own included' } else { 'outside \Microsoft\' }
Write-Output ('== Scheduled tasks, {0} ==' -f $scope)
$limit = 400
$shown = @($rows | Select-Object -First $limit)
# One very long path would push every row's other columns off the screen: the table gets its start and a number,
# and the whole path is listed below.
$longPaths = @()
foreach ($row in $shown) {
    if ($row.Task.Length -gt 100) {
        $longPaths += '[{0}] {1}' -f ($longPaths.Count + 1), $row.Task
        $row.Task = '{0}... [{1}]' -f $row.Task.Substring(0, 90), $longPaths.Count
    }
}
if ($rows.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table ($shown | Select-Object -Property Task, State, 'Runs as', 'Last run', Result, 'Next run', Program, Arguments)
    if ($rows.Count -gt $limit) { Write-Output ('... and {0} more tasks.' -f ($rows.Count - $limit)) }
}
Write-Output ''
if ($longPaths.Count -gt 0) {
    Write-Output '== Paths too long for the table =='
    $longPaths | ForEach-Object { Write-Output $_ }
    Write-Output ''
}
if ($unread.Count -gt 0) {
    Write-Output ('Folders that could not be read: {0}' -f ($unread -join ', '))
    Write-Output ''
}

$disabled = @($rows | Where-Object { $_.State -eq 'disabled' }).Count
$nonZero = @($rows | Where-Object { $_.ResultCode -ne 0 -and $harmless -notcontains $_.ResultCode }).Count
$noun = if ($rows.Count -eq 1) { 'scheduled task' } else { 'scheduled tasks' }
$which = if ($IncludeMicrosoft) { ', Windows'' own included' } else { ' outside \Microsoft\' }
Write-Output ('Result: {0} {1}{2} ({3} disabled, {4} whose last run ended with a result other than 0).' -f $rows.Count, $noun, $which, $disabled, $nonZero)
exit 0
