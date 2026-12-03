<#
.SYNOPSIS
Creates a System Restore point, to go back to if a change that follows goes wrong.

.DESCRIPTION
EasyRMM built-in script win.repair.create-restore-point. Changes the computer: a restore point is created (a shadow
copy of the system drive, which takes some of the space set aside for them). Nothing else is touched and no restart
is needed. System Protection is not turned on where it is off.
Exit code 0: the restore point was created, or Windows kept to one it made a short while ago, or this is Windows
Server, which has none. Exit code 1: System Protection is off, or Windows did not create the restore point.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateLength(1, 64)]
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9 .,_()#+:-]*$')]
    [string]$Description = 'EasyRMM'
)

$ErrorActionPreference = 'Stop'
# Windows' management service and its shadow copy service are asked on a second thread, and waited for no longer than
# this: a service that does not answer (a disk that stopped responding) must not hold the script until its run time
# is up. Creating the restore point itself takes up to a minute or two.
$askSeconds = 60
$createSeconds = 420
$script:Asking = [runspacefactory]::CreateRunspace()
$script:Asking.Open()

function Invoke-Ask {
    # Runs one cmdlet with its parameters. Returns TimedOut, Failure (the first line of its error), Items and Warnings.
    param([string]$Command, [hashtable]$Parameters, [int]$Seconds = $askSeconds)
    $answer = [pscustomobject]@{ TimedOut = $false; Failure = ''; Items = @(); Warnings = @() }
    $shell = [powershell]::Create()
    $shell.Runspace = $script:Asking
    [void]$shell.AddCommand($Command)
    foreach ($name in $Parameters.Keys) { [void]$shell.AddParameter($name, $Parameters[$name]) }
    [void]$shell.AddParameter('ErrorAction', 'Stop')
    $pending = $shell.BeginInvoke()
    if (-not $pending.AsyncWaitHandle.WaitOne(1000 * $Seconds)) {
        # The question is left where it hangs; it ends with the script.
        $answer.TimedOut = $true
        return $answer
    }
    try {
        $answer.Items = @($shell.EndInvoke($pending))
    } catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        $answer.Failure = (([string]$inner.Message) -split "\r?\n")[0].Trim()
    } finally {
        $answer.Warnings = @($shell.Streams.Warning | ForEach-Object { [string]$_.Message })
        $shell.Dispose()
    }
    return $answer
}

function Exit-NoAnswer {
    param([string]$Asked, [int]$Seconds)
    Write-Output ('Result: Windows did not answer in {0} seconds when asked {1}, so no restore point was created. A disk may have stopped responding.' -f $Seconds, $Asked)
    exit 1
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

# The restore points Windows has, newest first, with the time each was made.
function Get-RestorePoint {
    $asked = Invoke-Ask 'Get-CimInstance' @{ Namespace = 'root/default'; ClassName = 'SystemRestore' }
    if ($asked.TimedOut) { Exit-NoAnswer 'for the restore points' $askSeconds }
    $points = @($asked.Items)
    foreach ($point in ($points | Sort-Object -Property SequenceNumber -Descending)) {
        $created = $null
        try { $created = [System.Management.ManagementDateTimeConverter]::ToDateTime([string]$point.CreationTime) } catch { $created = $null }
        [pscustomobject]@{ Number = [int]$point.SequenceNumber; Created = $created; Description = [string]$point.Description }
    }
}

$asked = Invoke-Ask 'Get-CimInstance' @{ ClassName = 'Win32_OperatingSystem' }
if ($asked.TimedOut) { Exit-NoAnswer 'about the operating system' $askSeconds }
if ($asked.Failure) {
    Write-Output ('Result: no restore point was created: Windows could not be asked about itself: {0}' -f $asked.Failure)
    exit 1
}
$os = $asked.Items | Select-Object -First 1
if ($os.ProductType -ne 1) {
    Write-Output 'Result: this is Windows Server, which has no System Restore; there is nothing to create.'
    exit 0
}

$systemDrive = $env:SystemDrive
$settings = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -ErrorAction SilentlyContinue
$policy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore' -ErrorAction SilentlyContinue
# Windows lists the volumes System Protection is on for here, as \\?\Volume{...}\:(C:).
$clients = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients' -ErrorAction SilentlyContinue
$protected = @()
if ($clients) {
    $protected = @(@($clients.'{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}') | Where-Object { $_ -match '\(([A-Za-z]:)\)' } | ForEach-Object { $Matches[1].ToUpperInvariant() })
}
$byPolicy = [bool]($policy -and $policy.DisableSR -eq 1)
$isOn = (-not $byPolicy) -and $settings -and ($settings.RPSessionInterval -eq 1) -and ($protected -contains $systemDrive.ToUpperInvariant())

Write-Output '== System Protection =='
Write-Pair 'For drive' $systemDrive
Write-Pair 'State' $(if ($byPolicy) { 'off, by policy' } elseif ($isOn) { 'on' } else { 'off' })
$before = @(Get-RestorePoint)
Write-Pair 'Restore points' $before.Count
if ($before.Count -gt 0 -and $before[0].Created) {
    Write-Pair 'Newest' ('{0}  {1}' -f $before[0].Created.ToString('yyyy-MM-dd HH:mm'), $before[0].Description)
}
Write-Output ''

if (-not $isOn) {
    $why = if ($byPolicy) { 'a policy turns System Restore off' } else { 'System Protection is off for {0}' -f $systemDrive }
    Write-Output ('Result: no restore point was created: {0}. This script does not turn it on.' -f $why)
    exit 1
}

# Windows makes no second restore point within a time it keeps in the registry (24 hours unless set otherwise):
# it then says so as a warning and does nothing. Whether there is a new one shows in the list afterwards.
$frequency = 1440
if ($null -ne $settings.SystemRestorePointCreationFrequency) { $frequency = [int]$settings.SystemRestorePointCreationFrequency }
$highest = if ($before.Count -gt 0) { $before[0].Number } else { 0 }
$made = Invoke-Ask 'Checkpoint-Computer' @{ Description = $Description; RestorePointType = 'MODIFY_SETTINGS' } $createSeconds
if ($made.TimedOut) {
    Write-Output ('Result: Windows did not finish the restore point in {0} minutes. It was left, and Windows may still be at it: look at the list of restore points later.' -f ($createSeconds / 60))
    exit 1
}
$failure = $made.Failure
$warned = $made.Warnings
$after = @(Get-RestorePoint)
$new = @($after | Where-Object { $_.Number -gt $highest }) | Select-Object -First 1

Write-Output '== Outcome =='
if ($new) {
    Write-Pair 'Created' ('number {0}, {1}, "{2}"' -f $new.Number, $(if ($new.Created) { $new.Created.ToString('yyyy-MM-dd HH:mm') } else { 'just now' }), $new.Description)
    Write-Output ''
    Write-Output ('Result: the restore point "{0}" was created (number {1}).' -f $new.Description, $new.Number)
    exit 0
}
if ($failure) {
    Write-Pair 'Windows refused' $failure
    Write-Output ''
    Write-Output ('Result: no restore point was created: {0}' -f $failure)
    exit 1
}
$age = $null
if ($before.Count -gt 0 -and $before[0].Created) { $age = [math]::Round(((Get-Date) - $before[0].Created).TotalMinutes) }
if ($null -ne $age -and $age -lt $frequency) {
    Write-Pair 'Created' 'none'
    Write-Pair 'Why' ('Windows makes one restore point in {0} minutes at most, and the newest is {1} minutes old' -f $frequency, $age)
    Write-Output ''
    Write-Output ('Result: no new restore point was created: Windows keeps to the one from {0} ("{1}"), which is less than {2} hours old.' -f $before[0].Created.ToString('yyyy-MM-dd HH:mm'), $before[0].Description, [math]::Round($frequency / 60))
    exit 0
}
$warning = (@($warned | ForEach-Object { "$_" }) -join ' ').Trim()
Write-Pair 'Created' 'none'
if ($warning) { Write-Pair 'Windows said' $warning }
Write-Output ''
Write-Output 'Result: no restore point was created, and Windows gave no reason. Look at the event log (source System Restore, VSS).'
exit 1
