<#
.SYNOPSIS
Turns fast startup on or off.

.DESCRIPTION
EasyRMM built-in script win.power.set-fast-startup. Changes the computer: the fast startup setting is switched.
It holds from the next time the computer is shut down; nothing restarts now. With fast startup, "Shut down" saves
Windows' core to disk instead of ending it, so a shutdown is no fresh start; a restart always is.
Fast startup needs hibernation: where that is off, the script says so. With -WhatIf it only says what it would do.
Exit code 0: fast startup is as asked (or already was, or would be set). Exit code 1: it was to be turned on and
hibernation is off, a group policy sets it, or Windows did not take the change.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('On', 'Off')]
    [string]$State
)

$ErrorActionPreference = 'Stop'

$settingKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
$policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System'

function Get-Number {
    # A number from the registry, or nothing when the value is not there.
    param([string]$Key, [string]$Name)
    $item = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
    if ($null -ne $item -and $null -ne $item.PSObject.Properties[$Name]) { return [int]$item.$Name }
    $null
}

function Test-Hibernation {
    # Whether hibernation is on: Windows' own switch, its default where the switch was never touched, and
    # otherwise whether there is a hibernation file.
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'
    $enabled = Get-Number -Key $key -Name 'HibernateEnabled'
    if ($null -eq $enabled) { $enabled = Get-Number -Key $key -Name 'HibernateEnabledDefault' }
    if ($null -ne $enabled) { return ($enabled -eq 1) }
    $null -ne (Get-ChildItem -LiteralPath ($env:SystemDrive + '\') -Filter 'hiberfil.sys' -Force -File -ErrorAction SilentlyContinue | Select-Object -First 1)
}

if (-not $State) {
    Write-Output 'Result: no state was given. Give -State and On or Off.'
    exit 1
}

$wanted = if ($State -eq 'On') { 1 } else { 0 }
$hibernation = Test-Hibernation
$before = Get-Number -Key $settingKey -Name 'HiberbootEnabled'
$policy = Get-Number -Key $policyKey -Name 'HiberbootEnabled'
$beforeText = if ($before -eq 1) { 'on' } else { 'off' }

Write-Output ('Hibernation:          {0}' -f $(if ($hibernation) { 'on' } else { 'off' }))
Write-Output ('Fast startup setting: {0}' -f $beforeText)
if ($null -ne $policy) { Write-Output ('Group policy:         sets fast startup {0}' -f $(if ($policy -eq 1) { 'on' } else { 'off' })) }
Write-Output ''

if ($null -ne $policy) {
    if ($policy -eq $wanted) {
        Write-Output ('Result: a group policy already keeps fast startup {0}. Nothing was changed.' -f $State.ToLower())
        exit 0
    }
    Write-Output ('Result: a group policy keeps fast startup {0}, and the policy wins. Change the policy; nothing was changed here.' -f $(if ($policy -eq 1) { 'on' } else { 'off' }))
    exit 1
}
if ($wanted -eq 1 -and -not $hibernation) {
    Write-Output 'Result: fast startup needs hibernation, which is off on this computer. Turn hibernation on first ("Turn hibernation on or off"); a computer that cannot hibernate cannot start fast either. Nothing was changed.'
    exit 1
}
if ($before -eq $wanted -or ($wanted -eq 0 -and $null -eq $before)) {
    $extra = if ($wanted -eq 1 -or $hibernation) { '' } else { ' Hibernation is off as well.' }
    Write-Output ('Result: fast startup was already {0}.{1} Nothing was changed.' -f $State.ToLower(), $extra)
    exit 0
}

if (-not $PSCmdlet.ShouldProcess('fast startup', ('turn {0}' -f $State.ToLower()))) {
    Write-Output ('Result: nothing was changed (dry run). Fast startup would be turned {0}.' -f $State.ToLower())
    exit 0
}

try {
    Set-ItemProperty -LiteralPath $settingKey -Name 'HiberbootEnabled' -Value $wanted -Type DWord
} catch {
    Write-Output ('Result: fast startup was not changed: {0}' -f $_.Exception.Message.Trim())
    exit 1
}
$after = Get-Number -Key $settingKey -Name 'HiberbootEnabled'
Write-Output ('Setting now:          {0}' -f $(if ($after -eq 1) { 'on' } else { 'off' }))
Write-Output ''
if ($after -ne $wanted) {
    Write-Output ('Result: fast startup was not changed: Windows kept the setting {0}.' -f $beforeText)
    exit 1
}
if ($wanted -eq 1) {
    Write-Output 'Result: fast startup was turned on. It holds from the next shutdown; a restart is still a full restart.'
} elseif ($hibernation) {
    Write-Output 'Result: fast startup was turned off. From the next shutdown on, "Shut down" ends Windows completely.'
} else {
    Write-Output 'Result: fast startup was turned off. Hibernation is off as well, so it was not in effect; it now stays off if hibernation is turned on.'
}
exit 0
