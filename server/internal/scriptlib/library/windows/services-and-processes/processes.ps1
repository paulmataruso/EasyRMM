<#
.SYNOPSIS
Lists the running processes: who each runs as, since when, its processor time, memory and program file.

.DESCRIPTION
EasyRMM built-in script win.services.processes. Read-only.
Command lines are left out on purpose: they can hold passwords.
Exit code 0 always, also when no process matches, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(0, 100)]
    [string]$Name = ''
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
Start-GiveUp -Seconds 100 -Text 'Windows'' management service (WMI) did not answer within 100 seconds, so the processes could not be listed. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    # The first column is a number, which PowerShell aligns to the right: only empty lines are dropped, so that the
    # spaces before the first heading stay and the headings stand over their columns.
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

function Get-Owner {
    # Who a process runs as, asked for one process. It answers for most of the protected processes too.
    param([int]$Id)
    try {
        $owner = Invoke-CimMethod -Query ('SELECT Handle FROM Win32_Process WHERE ProcessId = {0}' -f $Id) -MethodName GetOwner
        if ($owner.ReturnValue -eq 0) { return ('{0}\{1}' -f $owner.Domain, $owner.User) }
    } catch {
        return ''
    }
    ''
}

# At most this many rows are printed; a terminal server can have thousands of processes.
$limit = 400

# Only these properties are asked for. The command line is not among them.
$wanted = 'ProcessId', 'Name', 'CreationDate', 'KernelModeTime', 'UserModeTime', 'WorkingSetSize', 'ExecutablePath', 'SessionId'
$all = @(Get-CimInstance -ClassName Win32_Process -Property $wanted | Where-Object { $_.ProcessId -ne 0 })
$matching = $all
if ($Name) {
    # The text is looked for as it is: nothing in it is a wildcard.
    $matching = @($all | Where-Object { $_.Name -and $_.Name.IndexOf($Name, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
}
if ($matching.Count -eq 0) {
    Write-Output ('Result: none of the {0} processes matches (name contains "{1}").' -f $all.Count, $Name)
    exit 0
}

# Who each process runs as. Windows does not say it for a few of its own protected processes.
$users = @{}
try {
    foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue)) {
        $users[[int]$process.Id] = $process.UserName
    }
} catch {
    # Without the rights to ask, the table comes without the user.
    $users = @{}
}

$sorted = @($matching | Sort-Object -Property Name, ProcessId)
$rows = @($sorted | Select-Object -First $limit | ForEach-Object {
        [pscustomobject]@{
            PID         = $_.ProcessId
            Name        = $_.Name
            User        = [string]$users[[int]$_.ProcessId]
            Session     = $_.SessionId
            Started     = if ($_.CreationDate) { $_.CreationDate.ToString('yyyy-MM-dd HH:mm') } else { '' }
            'CPU s'     = [math]::Round(([double]$_.KernelModeTime + [double]$_.UserModeTime) / 1e7, 1)
            'Memory MB' = [math]::Round($_.WorkingSetSize / 1MB, 1)
            Path        = $_.ExecutablePath
        }
    })
# Asked one by one where the quick way gave no user; bounded, so that the list stays fast.
$asked = 0
foreach ($row in $rows) {
    if (-not $row.User -and $asked -lt 60) {
        $row.User = Get-Owner -Id $row.PID
        $asked++
    }
}
Write-Table $rows
Write-Output ''
if ($sorted.Count -gt $limit) {
    Write-Output ('{0} more processes are not shown. Narrow the list with -Name.' -f ($sorted.Count - $limit))
    Write-Output ''
}

$bytes = ($matching | Measure-Object -Property WorkingSetSize -Sum).Sum
$memory = if ($bytes -ge 1GB) { '{0} GB' -f [math]::Round($bytes / 1GB, 1) } else { '{0} MB' -f [math]::Round($bytes / 1MB) }
if ($Name) {
    $match = if ($matching.Count -eq 1) { 'matches' } else { 'match' }
    Write-Output ('Result: {0} of {1} processes {2} (name contains "{3}"), holding {4} of memory.' -f $matching.Count, $all.Count, $match, $Name, $memory)
} else {
    $programs = @($matching | ForEach-Object { $_.Name } | Sort-Object -Unique).Count
    Write-Output ('Result: {0} processes of {1} different programs; together they hold {2} of memory.' -f $all.Count, $programs, $memory)
}
exit 0
