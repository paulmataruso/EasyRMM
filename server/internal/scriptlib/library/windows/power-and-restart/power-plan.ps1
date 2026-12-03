<#
.SYNOPSIS
Shows the active power plan and its sleep settings, and whether hibernation and fast startup are on.

.DESCRIPTION
EasyRMM built-in script win.power.plan. Read-only.
It reads Windows' power settings themselves, not the text of powercfg, so it works in every language of Windows.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so the power settings could not be read. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-14} {1}' -f ($Name + ':'), $Value)
}

# The plans every Windows knows, by their fixed identifiers. Their names are translated; these are not.
$knownPlans = @{
    '381b4222-f694-41f0-9685-ff5bb260df2e' = 'Balanced'
    '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' = 'High performance'
    'a1841308-3541-4fab-bc81-f71556f20b4a' = 'Power saver'
    'e9a42b02-d5df-448d-aa00-03f14749eb61' = 'Ultimate Performance'
}

# The settings shown, by their fixed identifiers, and what their numbers mean.
$actions = @{ 0 = 'do nothing'; 1 = 'sleep'; 2 = 'hibernate'; 3 = 'shut down'; 4 = 'turn off the display' }
$settings = @(
    @{ Id = '3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e'; Name = 'Turn off the display after'; Kind = 'seconds' }
    @{ Id = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'; Name = 'Sleep after'; Kind = 'seconds' }
    @{ Id = '9d7815a6-7ee4-497e-8888-515a05f02364'; Name = 'Hibernate after'; Kind = 'seconds' }
    @{ Id = '5ca83367-6e45-459f-a27b-476b1d01c936'; Name = 'When the lid is closed'; Kind = 'action' }
    @{ Id = '7648efa3-dd9c-4e3e-b566-50f929386280'; Name = 'Power button'; Kind = 'action' }
    @{ Id = '96996bc0-ad50-47ec-923b-6f41874dd9eb'; Name = 'Sleep button'; Kind = 'action' }
    @{ Id = 'bd3b718a-0680-4d9d-8ab2-e1d2b4ac806d'; Name = 'Wake timers'; Kind = 'timers' }
)

function Format-Setting {
    param($Value, [string]$Kind)
    if ($null -eq $Value) { return 'not set' }
    $number = [int64]$Value
    if ($Kind -eq 'seconds') {
        if ($number -eq 0) { return 'never' }
        if ($number % 60 -eq 0) { return ('{0} minutes' -f ($number / 60)) }
        return ('{0} seconds' -f $number)
    }
    if ($Kind -eq 'timers') {
        return @('not allowed', 'allowed', 'important ones only')[[math]::Min(2, [math]::Max(0, $number))]
    }
    if ($actions.ContainsKey([int]$number)) { return $actions[[int]$number] }
    'value {0}' -f $number
}

try {
    $plans = @(Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerPlan)
} catch {
    Write-Output ('Result: Windows did not give its power plans: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
$active = $null
$others = @()
foreach ($plan in $plans) {
    $id = ''
    if ([string]$plan.InstanceID -match '\{([0-9a-fA-F-]{36})\}') { $id = $Matches[1].ToLowerInvariant() }
    $name = if ($knownPlans.ContainsKey($id)) { $knownPlans[$id] } else { [string]$plan.ElementName }
    if ($plan.IsActive) {
        $active = [pscustomobject]@{ Id = $id; Name = $name }
    } else {
        $others += $name
    }
}
if ($null -eq $active) {
    Write-Output 'Result: Windows names no active power plan on this computer.'
    exit 0
}

Write-Output '== Power plan =='
Write-Pair 'Active plan' ('{0} ({1})' -f $active.Name, $active.Id)
Write-Pair 'Other plans' $(if ($others.Count -gt 0) { ($others | Sort-Object) -join ', ' } else { 'none' })
$battery = @(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue).Count -gt 0
Write-Pair 'Battery' $(if ($battery) { 'yes' } else { 'none: the "On battery" column does not apply to this computer' })
Write-Output ''

# The values of the active plan, on mains (AC) and on battery (DC). Windows has well over a thousand such
# values, of every plan: only the active plan's are asked for.
$values = @{}
$ofActivePlan = "InstanceID LIKE '%{0}%'" -f $active.Id
foreach ($index in @(Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerSettingDataIndex -Filter $ofActivePlan)) {
    if ([string]$index.InstanceID -match '\{([0-9a-fA-F-]{36})\}\\(AC|DC)\\\{([0-9a-fA-F-]{36})\}' -and $Matches[1] -eq $active.Id) {
        $values[$Matches[3].ToLowerInvariant() + '/' + $Matches[2]] = $index.SettingIndexValue
    }
}
# A group policy can set a value over the plan's own; it then wins, and the plan cannot change it.
$policyRoot = 'HKLM:\SOFTWARE\Policies\Microsoft\Power\PowerSettings\'
$byPolicy = 0
$rows = @(foreach ($setting in $settings) {
        $mains = $values[$setting.Id + '/AC']
        $onBattery = $values[$setting.Id + '/DC']
        $policy = Get-ItemProperty -LiteralPath ($policyRoot + $setting.Id) -ErrorAction SilentlyContinue
        $mark = ''
        if ($null -ne $policy) {
            if ($null -ne $policy.PSObject.Properties['ACSettingIndex']) { $mains = $policy.ACSettingIndex }
            if ($null -ne $policy.PSObject.Properties['DCSettingIndex']) { $onBattery = $policy.DCSettingIndex }
            $mark = 'yes'
            $byPolicy++
        }
        [pscustomobject]@{
            Setting           = $setting.Name
            'On mains'        = Format-Setting -Value $mains -Kind $setting.Kind
            'On battery'      = Format-Setting -Value $onBattery -Kind $setting.Kind
            'Set by a policy' = $mark
        }
    })
Write-Output '== Settings of the active plan =='
if ($byPolicy -eq 0) {
    Write-Table ($rows | Select-Object -Property Setting, 'On mains', 'On battery')
} else {
    Write-Table $rows
}
Write-Output ''

Write-Output '== Hibernation and fast startup =='
$power = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -ErrorAction SilentlyContinue
$hibernation = $null
if ($null -ne $power -and $null -ne $power.PSObject.Properties['HibernateEnabled']) {
    $hibernation = [int]$power.HibernateEnabled -eq 1
} elseif ($null -ne $power -and $null -ne $power.PSObject.Properties['HibernateEnabledDefault']) {
    $hibernation = [int]$power.HibernateEnabledDefault -eq 1
}
$file = Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Filter 'hiberfil.sys' -Force -File -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $hibernation) { $hibernation = $null -ne $file }
$hibernationText = if ($hibernation) { 'on' } else { 'off' }
if ($null -ne $file) { $hibernationText += ' (the hibernation file takes {0} GB)' -f [math]::Round($file.Length / 1GB, 1) }
Write-Pair 'Hibernation' $hibernationText

$session = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -ErrorAction SilentlyContinue
$fastSetting = $null -ne $session -and $null -ne $session.PSObject.Properties['HiberbootEnabled'] -and [int]$session.HiberbootEnabled -eq 1
$fastPolicy = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' -ErrorAction SilentlyContinue
$fastNote = ''
if ($null -ne $fastPolicy -and $null -ne $fastPolicy.PSObject.Properties['HiberbootEnabled']) {
    $fastSetting = [int]$fastPolicy.HiberbootEnabled -eq 1
    $fastNote = ' (set by a policy)'
}
$fast = $fastSetting -and $hibernation
$fastText = if ($fast) { 'on' } elseif ($fastSetting) { 'off: it is switched on, but needs hibernation, which is off' } else { 'off' }
Write-Pair 'Fast startup' ($fastText + $fastNote)
Write-Output ''

# The first two rows are the display and the sleep time.
$display = $rows[0].'On mains'
$sleep = $rows[1].'On mains'
$displayText = if ($display -eq 'never') { 'the display stays on' } else { 'the display turns off after {0}' -f $display }
$sleepText = if ($sleep -eq 'never') { 'the computer never sleeps' } else { 'the computer sleeps after {0}' -f $sleep }
Write-Output ('Result: plan {0}; on mains {1} and {2}; hibernation {3}, fast startup {4}.' -f $active.Name, $displayText, $sleepText, $(if ($hibernation) { 'on' } else { 'off' }), $(if ($fast) { 'on' } else { 'off' }))
exit 0
