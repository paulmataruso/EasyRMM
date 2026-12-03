<#
.SYNOPSIS
Makes Balanced, High performance or Power saver the computer's active power plan.

.DESCRIPTION
EasyRMM built-in script win.power.set-plan. Changes the computer: the active power plan is switched, for every
user and at once. The plans' own settings are not touched, and no restart is needed. With -WhatIf it only says
what it would do.
Exit code 0: the plan is active (or already was, or would be made active). Exit code 1: the computer does not
have the plan, or Windows did not switch to it.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Balanced', 'HighPerformance', 'PowerSaver')]
    [string]$Plan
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

# The plans every Windows knows, by their fixed identifiers. Their names are translated; these are not.
$knownPlans = @{
    Balanced        = '381b4222-f694-41f0-9685-ff5bb260df2e'
    HighPerformance = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
    PowerSaver      = 'a1841308-3541-4fab-bc81-f71556f20b4a'
}
$knownNames = @{
    '381b4222-f694-41f0-9685-ff5bb260df2e' = 'Balanced'
    '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' = 'High performance'
    'a1841308-3541-4fab-bc81-f71556f20b4a' = 'Power saver'
    'e9a42b02-d5df-448d-aa00-03f14749eb61' = 'Ultimate Performance'
}

function Get-Plans {
    # The computer's plans: identifier, name, and which one is active.
    foreach ($one in @(Get-CimInstance -Namespace 'root\cimv2\power' -ClassName Win32_PowerPlan)) {
        $id = ''
        if ([string]$one.InstanceID -match '\{([0-9a-fA-F-]{36})\}') { $id = $Matches[1].ToLowerInvariant() }
        [pscustomobject]@{
            Id     = $id
            Name   = if ($knownNames.ContainsKey($id)) { $knownNames[$id] } else { [string]$one.ElementName }
            Active = [bool]$one.IsActive
        }
    }
}

if (-not $Plan) {
    Write-Output 'Result: no plan was named. Give -Plan and one of Balanced, HighPerformance, PowerSaver.'
    exit 1
}

try {
    $plans = @(Get-Plans)
} catch {
    Write-Output ('Result: Windows did not give its power plans: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
$wantedId = $knownPlans[$Plan]
$wanted = $plans | Where-Object { $_.Id -eq $wantedId } | Select-Object -First 1
$before = $plans | Where-Object { $_.Active } | Select-Object -First 1
$beforeName = if ($null -ne $before) { $before.Name } else { 'none' }

Write-Output ('Plans on this computer: {0}' -f (($plans | ForEach-Object { $_.Name } | Sort-Object) -join ', '))
Write-Output ('Active plan before:     {0}' -f $beforeName)

if ($null -eq $wanted) {
    Write-Output ''
    Write-Output ('Result: this computer does not have the plan {0}. Computers that sleep with the screen off and stay connected (Modern Standby) have Balanced only. Nothing was changed, and no plan was made.' -f $knownNames[$wantedId])
    exit 1
}
if ($wanted.Active) {
    Write-Output ''
    Write-Output ('Result: {0} was already the active plan. Nothing was changed.' -f $wanted.Name)
    exit 0
}

[void]$script:Answered.Set()
if (-not $PSCmdlet.ShouldProcess($wanted.Name, 'make the active power plan')) {
    Write-Output ''
    Write-Output ('Result: nothing was changed (dry run). The active plan would be switched from {0} to {1}.' -f $beforeName, $wanted.Name)
    exit 0
}

$powercfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$said = Invoke-Native -File $powercfg -Arguments @('/setactive', $wantedId)
$after = @(Get-Plans) | Where-Object { $_.Active } | Select-Object -First 1
$afterName = if ($null -ne $after) { $after.Name } else { 'none' }
Write-Output ('Active plan now:        {0}' -f $afterName)
Write-Output ''
if ($script:NativeExit -ne 0 -or $null -eq $after -or $after.Id -ne $wantedId) {
    $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('powercfg: {0}' -f $_.Trim()) }
    Write-Output ('Result: the active plan was not switched to {0} (powercfg ended with code {1}). A group policy can fix the plan.' -f $wanted.Name, $script:NativeExit)
    exit 1
}
Write-Output ('Result: the active power plan was switched from {0} to {1}.' -f $beforeName, $wanted.Name)
exit 0
