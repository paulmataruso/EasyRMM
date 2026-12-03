<#
.SYNOPSIS
Sets after how many idle minutes the computer sleeps and the display turns off, on mains or on battery.

.DESCRIPTION
EasyRMM built-in script win.power.set-sleep-timeouts. Changes the computer: the sleep time, the display time or
both are set in the active power plan, for mains power or, with -OnBattery, for battery power. It holds for every
user and at once; no restart is needed. With -WhatIf it only says what it would do.
Exit code 0: the times are as asked (or already were, or would be set). Exit code 1: no time was given, a group
policy sets the value, or Windows did not take the change.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(0, 1440)]
    [int]$SleepMinutes,

    [ValidateRange(0, 1440)]
    [int]$DisplayMinutes,

    [switch]$OnBattery
)

$ErrorActionPreference = 'Stop'

# Under -WhatIf, PowerShell would also "not do" the loading of its CIM cmdlets and print a line for each alias
# they define. Load them first, with the dry run off for that moment only.
if ($WhatIfPreference) {
    $WhatIfPreference = $false
    Import-Module -Name CimCmdlets
    $WhatIfPreference = $true
}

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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so nothing was changed. Look at the computer: WMI may have stopped responding.'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

# The two settings by their fixed identifiers, and the words powercfg has for them (which are not translated).
$sleepId = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'
$displayId = '3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e'
$source = if ($OnBattery) { 'DC' } else { 'AC' }
$sourceName = if ($OnBattery) { 'on battery' } else { 'on mains' }
$suffix = if ($OnBattery) { 'dc' } else { 'ac' }

function Get-Timeouts {
    # The sleep and display times of the active plan for the power source, in seconds; nothing where Windows has none.
    $plan = Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerPlan | Where-Object { $_.IsActive } | Select-Object -First 1
    $found = @{ Plan = ''; Sleep = $null; Display = $null }
    if ($null -eq $plan -or [string]$plan.InstanceID -notmatch '\{([0-9a-fA-F-]{36})\}') { return $found }
    $planId = $Matches[1]
    $found.Plan = [string]$plan.ElementName
    # Windows has well over a thousand such values, of every plan: only the active plan's are asked for.
    $ofActivePlan = "InstanceID LIKE '%{0}%'" -f $planId
    foreach ($index in @(Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerSettingDataIndex -Filter $ofActivePlan)) {
        if ([string]$index.InstanceID -match '\{([0-9a-fA-F-]{36})\}\\(AC|DC)\\\{([0-9a-fA-F-]{36})\}' -and $Matches[1] -eq $planId -and $Matches[2] -eq $source) {
            if ($Matches[3] -eq $sleepId) { $found.Sleep = [int64]$index.SettingIndexValue }
            if ($Matches[3] -eq $displayId) { $found.Display = [int64]$index.SettingIndexValue }
        }
    }
    $found
}

function Format-Time {
    # "sleep after 15 minutes", "display off never".
    param([string]$What, $Seconds)
    if ($null -eq $Seconds) { return ('{0} not set' -f $What) }
    if ($Seconds -eq 0) { return ('{0} never' -f $What) }
    if ($Seconds % 60 -eq 0) { return ('{0} after {1} minutes' -f $What, ($Seconds / 60)) }
    '{0} after {1} seconds' -f $What, $Seconds
}

$setSleep = $PSBoundParameters.ContainsKey('SleepMinutes')
$setDisplay = $PSBoundParameters.ContainsKey('DisplayMinutes')
if (-not $setSleep -and -not $setDisplay) {
    Write-Output 'Result: no time was given. Give -SleepMinutes, -DisplayMinutes or both, each from 0 to 1440; 0 is never.'
    exit 1
}

try {
    $before = Get-Timeouts
} catch {
    Write-Output ('Result: Windows did not give its power settings: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
Write-Output ('{0,-19} {1}' -f 'Active plan:', $before.Plan)
Write-Output ('{0,-19} {1}, {2}' -f ('Before, {0}:' -f $sourceName), (Format-Time 'sleep' $before.Sleep), (Format-Time 'display off' $before.Display))

# A group policy that sets one of the values wins over the plan, which then cannot change it.
foreach ($one in @(@{ Wanted = $setSleep; Id = $sleepId; Name = 'sleep' }, @{ Wanted = $setDisplay; Id = $displayId; Name = 'display' })) {
    $policy = Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Policies\Microsoft\Power\PowerSettings\' + $one.Id) -ErrorAction SilentlyContinue
    if ($one.Wanted -and $null -ne $policy -and $null -ne $policy.PSObject.Properties[$source + 'SettingIndex']) {
        Write-Output ''
        Write-Output ('Result: a group policy sets the {0} time {1} on this computer, and the policy wins. Change the policy; nothing was changed here.' -f $one.Name, $sourceName)
        exit 1
    }
}

$changes = @()
if ($setSleep -and $before.Sleep -ne 60 * $SleepMinutes) { $changes += @{ Word = 'standby-timeout-' + $suffix; Minutes = $SleepMinutes; Name = 'sleep' } }
if ($setDisplay -and $before.Display -ne 60 * $DisplayMinutes) { $changes += @{ Word = 'monitor-timeout-' + $suffix; Minutes = $DisplayMinutes; Name = 'display off' } }
if ($changes.Count -eq 0) {
    Write-Output ''
    Write-Output ('Result: the times {0} were already as asked. Nothing was changed.' -f $sourceName)
    exit 0
}

[void]$script:Answered.Set()
$what = ($changes | ForEach-Object { Format-Time $_.Name (60 * $_.Minutes) }) -join ', '
if (-not $PSCmdlet.ShouldProcess(('the active power plan, {0}' -f $sourceName), ('set {0}' -f $what))) {
    Write-Output ''
    Write-Output ('Result: nothing was changed (dry run). {0} it would be set: {1}.' -f ($sourceName.Substring(0, 1).ToUpper() + $sourceName.Substring(1)), $what)
    exit 0
}

$powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$failed = @()
foreach ($change in $changes) {
    $said = Invoke-Native -File $powercfg -Arguments @('/change', $change.Word, [string]$change.Minutes)
    if ($script:NativeExit -ne 0) {
        $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('powercfg: {0}' -f $_.Trim()) }
        $failed += '{0} (powercfg ended with code {1})' -f $change.Name, $script:NativeExit
    }
}

$after = Get-Timeouts
Write-Output ('{0,-19} {1}, {2}' -f ('Now, {0}:' -f $sourceName), (Format-Time 'sleep' $after.Sleep), (Format-Time 'display off' $after.Display))
Write-Output ''
if ($setSleep -and $after.Sleep -ne 60 * $SleepMinutes -and $failed.Count -eq 0) { $failed += 'Windows kept: {0}' -f (Format-Time 'sleep' $after.Sleep) }
if ($setDisplay -and $after.Display -ne 60 * $DisplayMinutes -and $failed.Count -eq 0) { $failed += 'Windows kept: {0}' -f (Format-Time 'display off' $after.Display) }
if ($failed.Count -gt 0) {
    Write-Output ('Result: not everything was set {0}: {1}.' -f $sourceName, ($failed -join '; '))
    exit 1
}
Write-Output ('Result: {0} it is now set: {1}.' -f ($sourceName.Substring(0, 1).ToUpper() + $sourceName.Substring(1)), $what)
exit 0
