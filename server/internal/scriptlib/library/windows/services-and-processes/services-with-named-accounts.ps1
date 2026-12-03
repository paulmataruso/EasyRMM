<#
.SYNOPSIS
Lists the services that run as a named account instead of one of Windows' own service accounts.

.DESCRIPTION
EasyRMM built-in script win.services.named-accounts. Read-only. It shows account names only, never a password.
Exit code 0 always, also when there is none, unless Windows cannot be asked at all.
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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so the services could not be checked. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

function Get-Plain {
    # An account name for comparing: lower case, without spaces.
    param([string]$Account)
    ($Account -replace ' ', '').ToLowerInvariant()
}

# Windows' own service accounts: Local System, Local Service and Network Service. Services name them in English
# as a rule, but an installer may have used the name in the computer's language, so both are known here.
$own = @('LocalSystem', 'NT AUTHORITY\SYSTEM', 'NT AUTHORITY\LocalService', 'NT AUTHORITY\NetworkService') | ForEach-Object { Get-Plain $_ }
foreach ($sid in 'S-1-5-18', 'S-1-5-19', 'S-1-5-20') {
    try {
        $translated = (New-Object -TypeName System.Security.Principal.SecurityIdentifier -ArgumentList $sid).Translate([System.Security.Principal.NTAccount]).Value
        $own += Get-Plain $translated
    } catch {
        # The English names above are enough when Windows cannot say its own.
        continue
    }
}

$services = @(Get-CimInstance -ClassName Win32_Service | Where-Object { $_.StartName } | Sort-Object -Property Name)
$named = @()
$virtual = @()
foreach ($service in $services) {
    $account = [string]$service.StartName
    if ($own -contains (Get-Plain $account)) { continue }
    $startup = if ($service.StartMode -eq 'Auto') { 'Automatic' } else { $service.StartMode }
    $domain = ''
    $user = $account
    if ($account.Contains('\')) { $domain, $user = $account.Split('\', 2) }
    if ($domain -eq 'NT SERVICE') {
        # A virtual account: Windows makes it for the one service, and it has no password anyone manages.
        $virtual += [pscustomobject]@{ Name = $service.Name; 'Display name' = $service.DisplayName; Account = $account; State = $service.State; Startup = $startup }
        continue
    }
    $kind = if ($user.EndsWith('$')) {
        'managed service account'
    } elseif ($domain -eq '.' -or $domain -eq $env:COMPUTERNAME) {
        'local account'
    } else {
        'domain account'
    }
    $named += [pscustomobject]@{ Name = $service.Name; 'Display name' = $service.DisplayName; Account = $account; Kind = $kind; State = $service.State; Startup = $startup }
}

Write-Output '== Services that run as a named account =='
if ($named.Count -eq 0) {
    Write-Output 'None.'
} else {
    Write-Table $named
}
Write-Output ''
if ($virtual.Count -gt 0) {
    Write-Output '== Services that run as a virtual account (no password to manage) =='
    Write-Table $virtual
    Write-Output ''
}

if ($named.Count -eq 0) {
    Write-Output ('Result: no service runs as a named account ({0} services looked at, {1} with a virtual account).' -f $services.Count, $virtual.Count)
    exit 0
}
$accounts = @($named | ForEach-Object { $_.Account } | Sort-Object -Unique)
$plural = if ($named.Count -eq 1) { 'service runs' } else { 'services run' }
Write-Output ('Result: {0} {1} as a named account: {2}. A change of such an account''s password has to be made in each of its services as well.' -f $named.Count, $plural, ($accounts -join ', '))
exit 0
