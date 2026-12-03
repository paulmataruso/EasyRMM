<#
.SYNOPSIS
Restarts the computer after a delay, with a message for whoever is signed in.

.DESCRIPTION
EasyRMM built-in script win.power.restart. Changes the computer: it restarts when the delay is over. Programs
that are still open then are closed without saving. Until then the restart can be called off with "Cancel a
pending restart or shutdown". With -WhatIf it only says what it would do.
Exit code 0: the restart is planned (or would be), or nothing was done because someone is signed in and
-OnlyIfNobodySignedIn was given. Exit code 1: Windows did not take the request, as when a restart or shutdown
is planned already.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(0, 3600)]
    [int]$DelaySeconds = 60,

    [ValidateLength(0, 200)]
    [string]$Message = '',

    [switch]$OnlyIfNobodySignedIn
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
Start-GiveUp -Seconds 60 -Text 'Windows'' management service (WMI) did not answer within 60 seconds, so nothing was done. The computer was not restarted. Look at the computer: WMI may have stopped responding.'

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $lines = @(& $File @Arguments 2>&1 | ForEach-Object { "$_" }) } finally { $ErrorActionPreference = $previous }
    $script:NativeExit = $LASTEXITCODE
    $lines
}

function Get-SignedIn {
    # The people with a session on this computer: at the screen, locked, disconnected or over Remote Desktop.
    # A session other than number 0 belongs to a person once a process in it runs as a user account, which
    # shows in the account's identifier: S-1-5-21-... for local and domain accounts, S-1-12-1-... for Entra ID.
    # Asking is not a change, so it is done under -WhatIf as well.
    $windowsOwn = 'csrss.exe', 'winlogon.exe', 'wininit.exe', 'dwm.exe', 'fontdrvhost.exe', 'LogonUI.exe'
    $inSessions = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, Name, SessionId | Where-Object { $_.SessionId -ne 0 -and $windowsOwn -notcontains $_.Name })
    foreach ($session in @($inSessions | Group-Object -Property SessionId)) {
        # A person's session is full of that person's processes; a few tries find one.
        foreach ($process in @($session.Group | Select-Object -First 25)) {
            $query = 'SELECT Handle FROM Win32_Process WHERE ProcessId = {0}' -f [int]$process.ProcessId
            try {
                $sid = [string](Invoke-CimMethod -Query $query -MethodName GetOwnerSid -WhatIf:$false).Sid
                if ($sid -match '^S-1-5-21-' -or $sid -match '^S-1-12-1-') {
                    $owner = Invoke-CimMethod -Query $query -MethodName GetOwner -WhatIf:$false
                    Write-Output ('{0}\{1} (session {2})' -f $owner.Domain, $owner.User, $session.Name)
                    break
                }
            } catch {
                # The process has ended in the meantime: the next one answers.
                continue
            }
        }
    }
}

# The message becomes one argument of shutdown.exe. A double quote, or a backslash at its end, would let it
# reach beyond that argument, so neither is taken.
$Message = $Message.Trim()
if ($Message -match '["\x00-\x1f]' -or $Message.EndsWith('\')) {
    Write-Output 'Result: the message must not hold a double quote or a line break, nor end in a backslash. Nothing was done.'
    exit 1
}

$signedIn = @(Get-SignedIn)
[void]$script:Answered.Set()
Write-Output ('Signed in: {0}' -f $(if ($signedIn.Count -gt 0) { $signedIn -join ', ' } else { 'nobody' }))
$at = (Get-Date).AddSeconds($DelaySeconds)
Write-Output ('Delay:     {0} seconds, which is until {1} by this computer''s clock' -f $DelaySeconds, $at.ToString('yyyy-MM-dd HH:mm:ss'))
if ($Message) { Write-Output ('Message:   {0}' -f $Message) }
Write-Output ''

if ($OnlyIfNobodySignedIn -and $signedIn.Count -gt 0) {
    Write-Output ('Result: nothing was done: {0} signed in, and -OnlyIfNobodySignedIn was given. The computer was not restarted.' -f $(if ($signedIn.Count -eq 1) { '1 person is' } else { '{0} people are' -f $signedIn.Count }))
    exit 0
}

if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, ('restart in {0} seconds' -f $DelaySeconds))) {
    Write-Output ('Result: nothing was changed (dry run). {0} would restart in {1} seconds, at about {2}.' -f $env:COMPUTERNAME, $DelaySeconds, $at.ToString('HH:mm:ss'))
    exit 0
}

# /r restart, /f close programs that do not close by themselves, /t the delay, /d p:0:0 "planned, other" for the
# event log, /c the message. Each is its own argument.
$arguments = @('/r', '/f', '/t', [string]$DelaySeconds, '/d', 'p:0:0')
if ($Message) { $arguments += @('/c', $Message) }
$shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
$said = Invoke-Native -File $shutdown -Arguments $arguments
if ($script:NativeExit -eq 1190) {
    Write-Output 'Result: a restart or shutdown is planned on this computer already, so this one was not taken. "Cancel a pending restart or shutdown" calls the planned one off.'
    exit 1
}
if ($script:NativeExit -ne 0) {
    $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('shutdown: {0}' -f $_.Trim()) }
    Write-Output ('Result: Windows did not take the restart (shutdown.exe ended with code {0}). The computer was not restarted.' -f $script:NativeExit)
    exit 1
}
$at = (Get-Date).AddSeconds($DelaySeconds)
Write-Output ('Result: {0} restarts at {1} (in {2} seconds). Until then "Cancel a pending restart or shutdown" calls it off.' -f $env:COMPUTERNAME, $at.ToString('yyyy-MM-dd HH:mm:ss'), $DelaySeconds)
exit 0
