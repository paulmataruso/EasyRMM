<#
.SYNOPSIS
Restarts the computer only when Windows is waiting for a restart.

.DESCRIPTION
EasyRMM built-in script win.power.restart-if-pending. Changes the computer, but only when Windows needs it: it
then restarts when the delay is over, and programs that are still open are closed without saving. Windows needs
a restart when its servicing, Windows Update, or a new computer name or domain is waiting for one. Files that
wait to be replaced at the next start are shown, but are no reason by themselves: many installers leave some.
With -WhatIf it only says what it would do.
Exit code 3: a Hyper-V operation holds this computer (a virtual machine operation is running or stopped half-way), and nothing was done.
Exit code 0: no restart is needed, the restart is planned (or would be), or nothing was done because someone is
signed in and -OnlyIfNobodySignedIn was given. Exit code 1: a restart is needed and Windows did not take it.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(0, 3600)]
    [int]$DelaySeconds = 60,

    [switch]$OnlyIfNobodySignedIn
)

$ErrorActionPreference = 'Stop'

# A Hyper-V operation runs, or stopped half-way, on this computer (ADR-0099 section 1b.4): a restart now could damage a virtual machine.
# Its hold is in the registry, written by the operation before it began. By this computer's own clock a hold is live while the
# operation is under its ceiling and has not stalled; a hold that cannot be read counts as live. No hold at all is not a hold.
function Test-HyperVHold {
    try {
        $root = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $holds = $root.OpenSubKey('SOFTWARE\EasyRMM\HyperV\Hold')
        if ($null -eq $holds) { return $false }
        $now = [datetime]::UtcNow
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        foreach ($id in $holds.GetSubKeyNames()) {
            $live = $true
            try {
                $h = ConvertFrom-Json -InputObject ([string]($holds.OpenSubKey($id).GetValue('hold')))
                $started = [datetime]::Parse([string]$h.startedAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $last = [datetime]::Parse([string]$h.lastProgressAt, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
                $live = ((($now - $started).TotalSeconds -lt [double]$h.ceilingSeconds) -and (($now - $last).TotalSeconds -lt [double]$h.stalledLimitSeconds))
            } catch { $live = $true }
            if ($live) { return $true }
        }
    } catch { return $true }
    return $false
}
if (Test-HyperVHold) {
    Write-Output 'Result: held by a Hyper-V operation; not run. A virtual machine operation is running or stopped half-way on this computer, and a restart could damage a virtual machine. Nothing was changed.'
    exit 3
}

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

function Get-Text {
    # A text from the registry, or an empty one when the value is not there.
    param([string]$Key, [string]$Name)
    $item = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
    if ($null -ne $item -and $null -ne $item.PSObject.Properties[$Name]) { return [string]$item.$Name }
    ''
}

# Why Windows waits for a restart. Each is a mark Windows itself leaves in the registry until it has restarted.
$reasons = @()
if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
    $reasons += 'Windows servicing has installed or removed components'
}
if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
    $reasons += 'Windows Update has installed updates'
}
$nameNow = Get-Text -Key 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name 'ComputerName'
$nameNext = Get-Text -Key 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName'
if ($nameNow -and $nameNext -and $nameNow -ne $nameNext) {
    $reasons += 'the computer is to be renamed from {0} to {1}' -f $nameNow, $nameNext
}
$netlogon = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon' -ErrorAction SilentlyContinue
if ($null -ne $netlogon -and ($null -ne $netlogon.PSObject.Properties['JoinDomain'] -or $null -ne $netlogon.PSObject.Properties['AvoidSpnSet'])) {
    $reasons += 'the computer is joining a domain or changing its name in one'
}

# Shown, but no reason by itself.
$renames = 0
$sessionManager = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
if ($null -ne $sessionManager -and $null -ne $sessionManager.PSObject.Properties['PendingFileRenameOperations']) {
    # The list holds pairs: a file, and its new name or nothing when the file is to be removed.
    $renames = [math]::Ceiling(@($sessionManager.PendingFileRenameOperations).Count / 2)
}

Write-Output '== Is Windows waiting for a restart? =='
if ($reasons.Count -eq 0) {
    Write-Output 'No.'
} else {
    $reasons | ForEach-Object { Write-Output ('Yes: {0}.' -f $_) }
}
if ($renames -gt 0) {
    Write-Output ('{0} files wait to be replaced or removed at the next start, which by itself is no reason to restart.' -f $renames)
}
Write-Output ''

if ($reasons.Count -eq 0) {
    Write-Output 'Result: Windows is not waiting for a restart. The computer was not restarted.'
    exit 0
}

$signedIn = @(Get-SignedIn)
[void]$script:Answered.Set()
Write-Output ('Signed in: {0}' -f $(if ($signedIn.Count -gt 0) { $signedIn -join ', ' } else { 'nobody' }))
$at = (Get-Date).AddSeconds($DelaySeconds)
Write-Output ('Delay:     {0} seconds, which is until {1} by this computer''s clock' -f $DelaySeconds, $at.ToString('yyyy-MM-dd HH:mm:ss'))
Write-Output ''

if ($OnlyIfNobodySignedIn -and $signedIn.Count -gt 0) {
    Write-Output ('Result: Windows is waiting for a restart, but nothing was done: {0} signed in, and -OnlyIfNobodySignedIn was given.' -f $(if ($signedIn.Count -eq 1) { '1 person is' } else { '{0} people are' -f $signedIn.Count }))
    exit 0
}

if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, ('restart in {0} seconds' -f $DelaySeconds))) {
    Write-Output ('Result: nothing was changed (dry run). Windows is waiting for a restart, and {0} would restart in {1} seconds.' -f $env:COMPUTERNAME, $DelaySeconds)
    exit 0
}

# /r restart, /f close programs that do not close by themselves, /t the delay, /d p:2:4 "planned, operating
# system: reconfiguration" for the event log. Each is its own argument.
$shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
$said = Invoke-Native -File $shutdown -Arguments @('/r', '/f', '/t', [string]$DelaySeconds, '/d', 'p:2:4')
if ($script:NativeExit -eq 1190) {
    Write-Output 'Result: Windows is waiting for a restart, and a restart or shutdown is planned on this computer already, so this one was not taken.'
    exit 1
}
if ($script:NativeExit -ne 0) {
    $said | Where-Object { $_.Trim() } | ForEach-Object { Write-Output ('shutdown: {0}' -f $_.Trim()) }
    Write-Output ('Result: Windows is waiting for a restart and did not take it (shutdown.exe ended with code {0}). The computer was not restarted.' -f $script:NativeExit)
    exit 1
}
$at = (Get-Date).AddSeconds($DelaySeconds)
Write-Output ('Result: Windows was waiting for a restart; {0} restarts at {1} (in {2} seconds). Until then "Cancel a pending restart or shutdown" calls it off.' -f $env:COMPUTERNAME, $at.ToString('yyyy-MM-dd HH:mm:ss'), $DelaySeconds)
exit 0
