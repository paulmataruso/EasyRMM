<#
.SYNOPSIS
Lists the roles, role services and features installed on a Windows Server; on other Windows, the optional features that are turned on.

.DESCRIPTION
EasyRMM built-in script win.server.roles-and-features. Read-only.
Exit code 0: the list was made. Exit code 1: Windows did not give the list.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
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

try {
    $os = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_OperatingSystem' }) | Select-Object -First 1
} catch {
    Write-Output ('Result: Windows did not say what it is: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}
if ($script:NoAnswer) { Exit-NoAnswer 'asked what Windows this is' 'so the roles could not be listed' }
# ProductType 1 is a workstation; 2 is a domain controller and 3 another server.
$isServer = ($os.ProductType -ne 1)
$version = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
$installation = ''
if ($null -ne $version -and $version.InstallationType) { $installation = ' ({0} installation)' -f $version.InstallationType }
Write-Output ('{0}{1}' -f "$($os.Caption)".Trim(), $installation)
Write-Output ''

if (-not $isServer) {
    # Not a server: the optional Windows features that are turned on (state 1) are the nearest thing.
    Write-Output '== Optional Windows features that are turned on =='
    try {
        $features = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_OptionalFeature'; Filter = 'InstallState = 1' })
    } catch {
        Write-Output ('Result: Windows did not give the list of optional features: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
        exit 1
    }
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the optional features' 'so they could not be listed' }
    $features = @($features | Sort-Object -Property Name)
    if ($features.Count -eq 0) {
        Write-Output 'None.'
    } else {
        Write-Table @($features | ForEach-Object { [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.Caption } })
    }
    Write-Output ''
    Write-Output ('Result: this is not Windows Server, so it has no server roles; {0} optional Windows features are turned on.' -f $features.Count)
    exit 0
}

if (-not (Get-Command -Name Get-WindowsFeature -ErrorAction SilentlyContinue)) {
    # Without Server Manager's cmdlets, Windows still lists what is installed, though not of which kind.
    $plain = @()
    try { $plain = @(Invoke-Question 'Get-CimInstance' @{ ClassName = 'Win32_ServerFeature' }) } catch { $plain = @() }
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the installed features' 'so they could not be listed' }
    $plain = @($plain | Sort-Object -Property Name)
    if ($plain.Count -eq 0) {
        Write-Output 'Result: this server does not have the Server Manager cmdlets, and Windows gave no list of installed roles and features.'
        exit 1
    }
    Write-Output '== Installed roles, role services and features =='
    $plain | ForEach-Object { Write-Output ('  ' + $_.Name) }
    Write-Output ''
    Write-Output ('Result: {0} roles, role services and features are installed (this server does not say which is which).' -f $plain.Count)
    exit 0
}

try {
    $all = @(Invoke-Question 'Get-WindowsFeature' @{} 120)
    if ($script:NoAnswer) { Exit-NoAnswer 'asked for the roles and features' 'so they could not be listed' }
} catch {
    Write-Output ('Result: Windows did not give the list of roles and features: {0}' -f ("$($_.Exception.Message)" -replace '\s+', ' ').Trim())
    exit 1
}
$installed = @($all | Where-Object { $_.Installed })
$names = @{}
foreach ($feature in $all) { $names["$($feature.Name)"] = "$($feature.DisplayName)" }

function Get-Rows {
    # The installed items of one kind, with the item each belongs to.
    param([string]$Kind)
    @($installed | Where-Object { "$($_.FeatureType)" -eq $Kind } | ForEach-Object {
        $parent = "$($_.Parent)"
        if ($parent -ne '' -and $names.ContainsKey($parent)) { $parent = $names[$parent] }
        [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.DisplayName; 'Part of' = $parent }
    })
}

$roles = @(Get-Rows 'Role')
$services = @(Get-Rows 'Role Service')
$features = @(Get-Rows 'Feature')

Write-Output '== Roles =='
if ($roles.Count -eq 0) { Write-Output 'None.' } else { Write-Table @($roles | Select-Object -Property Name, 'Display name') }
Write-Output ''
Write-Output '== Role services =='
if ($services.Count -eq 0) { Write-Output 'None.' } else { Write-Table $services }
Write-Output ''
Write-Output '== Features =='
if ($features.Count -eq 0) { Write-Output 'None.' } else { Write-Table $features }
Write-Output ''

# An installation or removal that waits for a restart.
$pending = @($all | Where-Object { "$($_.InstallState)" -eq 'InstallPending' -or "$($_.InstallState)" -eq 'UninstallPending' })
if ($pending.Count -gt 0) {
    Write-Output '== Waiting for a restart =='
    Write-Table @($pending | ForEach-Object { [pscustomobject]@{ Name = $_.Name; 'Display name' = $_.DisplayName; State = "$($_.InstallState)" } })
    Write-Output ''
}

$result = 'Result: {0} roles, {1} role services and {2} features are installed' -f $roles.Count, $services.Count, $features.Count
if ($roles.Count -gt 0) { $result += '; the roles: ' + (($roles | ForEach-Object { $_.'Display name' }) -join ', ') }
$result += '.'
if ($pending.Count -gt 0) { $result += ' {0} changes wait for a restart.' -f $pending.Count }
Write-Output $result
exit 0
