<#
.SYNOPSIS
Shows the User Account Control settings that matter and fails when it is off or does not ask administrators.

.DESCRIPTION
EasyRMM built-in script win.security.uac-check. Read-only.
Exit code 0: User Account Control is on and administrators are asked before a program gets their rights.
Exit code 1: User Account Control is off, or administrators are elevated without a prompt.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$key = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction SilentlyContinue

# One setting as a number, with whether it is set at all: Windows uses its default for one that is not.
function Get-Setting {
    param([string]$Name, [int]$Default)
    $value = if ($null -ne $script:key) { $script:key.GetValue($Name, $null) } else { $null }
    if ($null -eq $value) {
        return [pscustomobject]@{ Value = $Default; Set = $false }
    }
    [pscustomobject]@{ Value = [int]$value; Set = $true }
}

function New-Row {
    param([string]$Setting, [string]$State, $From, [string]$Finding)
    $text = if ($From.Set) { $State } else { $State + ' (not set: the default)' }
    [pscustomobject]@{ Setting = $Setting; State = $text; Finding = $Finding }
}

$lua = Get-Setting 'EnableLUA' 1
$admin = Get-Setting 'ConsentPromptBehaviorAdmin' 5
$user = Get-Setting 'ConsentPromptBehaviorUser' 3
$desktop = Get-Setting 'PromptOnSecureDesktop' 1
$builtIn = Get-Setting 'FilterAdministratorToken' 0
$remote = Get-Setting 'LocalAccountTokenFilterPolicy' 0
$mode = Get-Setting 'TypeOfAdminApprovalMode' 1

$adminPrompts = @{
    0 = 'NO PROMPT: programs get administrator rights without asking'
    1 = 'asks for the password, on the secure desktop'
    2 = 'asks for consent, on the secure desktop'
    3 = 'asks for the password'
    4 = 'asks for consent'
    5 = 'asks for consent for programs that are not part of Windows'
}
$userPrompts = @{
    0 = 'requests for administrator rights are refused'
    1 = 'asks for an administrator''s password, on the secure desktop'
    3 = 'asks for an administrator''s password'
}

$uacOff = $lua.Value -eq 0
$noPrompt = $admin.Value -eq 0
$rows = @(
    New-Row 'User Account Control' $(if ($uacOff) { 'OFF' } else { 'on' }) $lua $(if ($uacOff) { 'FINDING' } else { 'ok' })
    New-Row 'Prompt for administrators' $(if ($adminPrompts.ContainsKey($admin.Value)) { $adminPrompts[$admin.Value] } else { 'value {0}' -f $admin.Value }) $admin $(if ($noPrompt) { 'FINDING' } else { 'ok' })
    New-Row 'Prompt for standard users' $(if ($userPrompts.ContainsKey($user.Value)) { $userPrompts[$user.Value] } else { 'value {0}' -f $user.Value }) $user 'info'
    New-Row 'Secure desktop for the prompt' $(if ($desktop.Value -ne 0) { 'on' } else { 'off: the prompt shows on the user''s desktop, where programs can reach it' }) $desktop 'info'
    New-Row 'Built-in Administrator account' $(if ($builtIn.Value -ne 0) { 'is asked like other administrators' } else { 'is never asked: everything it starts has full rights' }) $builtIn 'info'
    New-Row 'Local administrators over the network' $(if ($remote.Value -ne 0) { 'keep their administrator rights (the filter is off)' } else { 'lose their administrator rights (the filter is on)' }) $remote 'info'
)
# Windows 11 from 24H2 can keep administrator rights in a separate, hidden account ("administrator protection").
if ($mode.Set) {
    $rows += New-Row 'Administrator protection' $(if ($mode.Value -eq 2) { 'on' } else { 'off' }) $mode 'info'
}

Write-Output '== User Account Control =='
Write-Table $rows
Write-Output ''

if ($uacOff) {
    Write-Output 'Result: User Account Control is OFF: every program an administrator starts has full rights.'
    exit 1
}
if ($noPrompt) {
    Write-Output 'Result: User Account Control is on, but administrators are elevated WITHOUT a prompt, which protects no better than off.'
    exit 1
}
if ($adminPrompts.ContainsKey($admin.Value)) {
    Write-Output ('Result: User Account Control is on; for administrators it {0}.' -f $adminPrompts[$admin.Value])
} else {
    Write-Output ('Result: User Account Control is on; the prompt for administrators has a value this script does not know ({0}).' -f $admin.Value)
}
exit 0
