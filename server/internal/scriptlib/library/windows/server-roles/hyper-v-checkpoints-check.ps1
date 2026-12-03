<#
.SYNOPSIS
Lists the checkpoints that somebody made of this host's virtual machines, and fails when one is older than the limit.

.DESCRIPTION
EasyRMM built-in script win.server.hyper-v-checkpoints-check. Read-only.
Exit code 0: no checkpoint that somebody made is older than the limit; also when Hyper-V is not installed on
this computer. Exit code 1: at least one is older, or Hyper-V is installed and cannot be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 365)]
    [int]$MaxAgeDays = 7
)

$ErrorActionPreference = 'Stop'

# The most rows listed in each table.
$maxRows = 100

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Format-When {
    param([datetime]$Time)
    $Time.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

# A role's own service may stop answering on the very computer this script is run on to find out why, and a time
# limit on the question itself does not hold for it. So each question is put on a second thread and waited for only
# so long; without an answer the check says so and ends, instead of waiting for its whole timeout.
$questionSeconds = 60
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()
$script:NoAnswer = $false
$script:Waited = $questionSeconds

function Invoke-Question {
    # Runs one command, by its name and parameters, on the second thread and waits for it no longer than the limit.
    # Without an answer in time it returns nothing and sets $script:NoAnswer; the question stays behind and ends
    # with the script, and no further question can be asked. An error of the command is thrown here as it is.
    param([string]$Command, [hashtable]$Parameters = @{}, [int]$Seconds = $questionSeconds)
    $script:NoAnswer = $false
    $script:Waited = $Seconds
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        $script:NoAnswer = $true
        return
    }
    try {
        $shell.EndInvoke($pending)
    } catch {
        $cause = $_.Exception
        while ($null -ne $cause.InnerException) { $cause = $cause.InnerException }
        throw $cause
    } finally {
        $shell.Dispose()
    }
}

function Exit-NoAnswer {
    # The one way out when a question is not answered in time.
    param([string]$Asked, [string]$Consequence)
    Write-Output ('Result: Windows did not answer in {0} seconds ({1}), {2}. Look at the computer: the service may be stuck.' -f $script:Waited, $Asked, $Consequence)
    exit 1
}

$service = Get-Service -Name 'vmms' -ErrorAction SilentlyContinue
if ($null -eq $service) {
    Write-Output 'Result: this computer is not a Hyper-V host (the Hyper-V role is not installed), so there is nothing to check.'
    exit 0
}
# The cmdlets are named with their module: other products have cmdlets of the same names.
if (-not (Get-Command -Name Get-VMSnapshot -Module Hyper-V -ErrorAction SilentlyContinue)) {
    Write-Output 'Result: Hyper-V is installed, but its PowerShell cmdlets are not (the feature "Hyper-V Module for Windows PowerShell"), so the checkpoints cannot be read.'
    exit 1
}
if ($service.Status -ne 'Running') {
    Write-Output ('Result: the Hyper-V Virtual Machine Management service is {0}: the checkpoints cannot be read.' -f "$($service.Status)".ToLowerInvariant())
    exit 1
}

try {
    $all = @(Invoke-Question 'Hyper-V\Get-VMSnapshot' @{ VMName = '*' })
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the checkpoints' 'so they could not be checked' }
} catch {
    Write-Output ('Result: Hyper-V did not give its checkpoints: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}

# A checkpoint of the kind Standard is one that somebody made. Backup makes Recovery checkpoints, replication
# Replica ones, and a move of a machine Planned ones; those come and go by themselves. Windows 10 and 11 also make
# an automatic checkpoint each time a machine starts, and replace it at the next start.
$now = Get-Date
$made = @()
$others = @()
foreach ($checkpoint in $all) {
    $automatic = $false
    $flag = $checkpoint.PSObject.Properties['IsAutomaticCheckpoint']
    if ($null -ne $flag -and $flag.Value) { $automatic = $true }
    $item = [pscustomobject]@{
        Machine = $checkpoint.VMName
        Name    = $checkpoint.Name
        Kind    = if ($automatic) { 'Automatic' } else { "$($checkpoint.SnapshotType)" }
        Made    = $checkpoint.CreationTime
        Days    = [math]::Floor(($now - $checkpoint.CreationTime).TotalDays)
    }
    if ("$($checkpoint.SnapshotType)" -eq 'Standard' -and -not $automatic) { $made += $item } else { $others += $item }
}
$made = @($made | Sort-Object -Property Made)
$others = @($others | Sort-Object -Property Made)
$old = @($made | Where-Object { $_.Days -gt $MaxAgeDays })

Write-Output '== Checkpoints that somebody made, the oldest first =='
if ($made.Count -eq 0) {
    Write-Output 'None.'
} else {
    $rows = @($made | Select-Object -First $maxRows | ForEach-Object {
        [pscustomobject]@{
            'Virtual machine' = $_.Machine
            Checkpoint        = $_.Name
            Made              = Format-When $_.Made
            'Age in days'     = $_.Days
            Status            = if ($_.Days -gt $MaxAgeDays) { 'TOO OLD' } else { 'ok' }
        }
    })
    Write-Table $rows
    if ($made.Count -gt $maxRows) { Write-Output ('... and {0} newer ones.' -f ($made.Count - $maxRows)) }
}
Write-Output ''

if ($others.Count -gt 0) {
    Write-Output '== Checkpoints of backup, replication and Windows itself (not checked) =='
    $otherRows = @($others | Select-Object -First $maxRows | ForEach-Object {
        [pscustomobject]@{ 'Virtual machine' = $_.Machine; Checkpoint = $_.Name; Kind = $_.Kind; Made = Format-When $_.Made; 'Age in days' = $_.Days }
    })
    Write-Table $otherRows
    if ($others.Count -gt $maxRows) { Write-Output ('... and {0} newer ones.' -f ($others.Count - $maxRows)) }
    Write-Output 'These come and go by themselves. One that stays for days was left behind by a backup that failed.'
    Write-Output ''
}

if ($old.Count -gt 0) {
    $oldest = $old[0]
    Write-Output ('Result: {0} of {1} checkpoints that somebody made are older than {2} days; the oldest is "{3}" of {4}, {5} days old.' -f $old.Count, $made.Count, $MaxAgeDays, $oldest.Name, $oldest.Machine, $oldest.Days)
    exit 1
}
if ($made.Count -eq 0) {
    Write-Output 'Result: no virtual machine has a checkpoint that somebody made.'
    exit 0
}
Write-Output ('Result: none of the {0} checkpoints that somebody made is older than {1} days; the oldest is {2} days old.' -f $made.Count, $MaxAgeDays, $made[0].Days)
exit 0
