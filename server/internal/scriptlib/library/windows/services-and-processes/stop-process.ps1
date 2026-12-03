<#
.SYNOPSIS
Ends a process by its ID, or every process of a name, and says how many it ended.

.DESCRIPTION
EasyRMM built-in script win.services.stop-process. Changes the computer: the processes are ended at once, without
being asked to close, so anything they had not saved is lost. Processes they started keep running. With -WhatIf
it only says what it would do.
It never ends Windows' own critical processes, the antivirus, a process that runs a service Windows does not allow
to be stopped, or the EasyRMM agent and what runs this script.
Exit code 0: every process asked for was ended (or none was running, or would be ended). Exit code 1: a process
was refused or did not end, or the arguments do not say which process is meant.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(0, 128)]
    [string]$Name = '',

    [ValidateRange(0, 2147483647)]
    [int]$Id = 0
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
Start-GiveUp -Seconds 90 -Text 'Windows'' management service (WMI) did not answer within 90 seconds, so nothing was ended. Look at the computer: WMI may have stopped responding.'

function Write-Table {
    # The first column is a number, which PowerShell aligns to the right: only empty lines are dropped, so that the
    # spaces before the first heading stay and the headings stand over their columns.
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250) -split "\r?\n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ }
}

# The list of names: Windows' own processes that are never ended, wherever a program of that name is.
# Ending one stops Windows with a blue screen or a forced restart, signs everyone out, or takes every service
# or console program with it.
$criticalNames = @(
    'lsass',                # the security authority: Windows restarts within a minute when it ends
    'csrss',                # the runtime of each session: a blue screen
    'smss',                 # the session manager: a blue screen
    'wininit',              # starts the service manager and the security authority: a blue screen
    'services',             # the service control manager: a blue screen
    'winlogon',             # the sign-in process: its session ends, with everything in it
    'lsaiso',               # the isolated part of the security authority (Credential Guard)
    'svchost',              # the hosts of Windows' services: stop the service instead
    'conhost',              # the console hosts: ending them ends console programs, this script among them
    'system',               # the kernel itself and its parts, which are no programs
    'system idle process',
    'registry',
    'memory compression',
    'secure system'
)

# Microsoft Defender's processes. Other antivirus products are caught by the service guard below: they run as
# services that take no stop request.
$antivirusNames = @('msmpeng', 'nissrv', 'mpdefendercoreservice', 'securityhealthservice', 'mssense', 'sensendr', 'sensecncproxy', 'senseir')

# Protection, which no built-in script turns off: a process that runs one of these services is not ended.
$protectionServices = @('WinDefend', 'WdNisSvc', 'MDCoreSvc', 'Sense', 'webthreatdefsvc', 'SecurityHealthService', 'wscsvc', 'mpssvc', 'BFE', 'EventLog')

# The EasyRMM agent's own services (the agent, its remote access, its patching engine) and the folders its
# programs are in.
$agentServices = @('EasyRMMAgent', 'EasyRMMMeshAgent', 'EasyPatchAgent')
$agentFolders = @(
    (Join-Path $env:ProgramFiles 'EasyRMM'),
    (Join-Path $env:ProgramFiles 'EasyPatch Agent'),
    (Join-Path $env:ProgramData 'EasyRMM'),
    (Join-Path $env:ProgramData 'EasyPatch')
) | ForEach-Object { $_.TrimEnd('\') + '\' }

function Get-PlainName {
    # A process name for comparing: lower case, without .exe.
    param([string]$ProcessName)
    $plain = $ProcessName.Trim().ToLowerInvariant()
    if ($plain.EndsWith('.exe')) { $plain = $plain.Substring(0, $plain.Length - 4) }
    $plain
}

$Name = $Name.Trim()
if (($Name -and $Id -gt 0) -or (-not $Name -and $Id -le 0)) {
    Write-Output 'Result: give either -Name (a process name, as "Processes" lists it) or -Id (a process ID), and not both. Nothing was ended.'
    exit 1
}
if ($Name -match '[\\/:*?"<>|]') {
    Write-Output ('Result: "{0}" is not a process name: give the name alone, without a folder or a wildcard. Nothing was ended.' -f $Name)
    exit 1
}

# The list of names is asked first, before anything is looked up.
if ($Name) {
    $plain = Get-PlainName $Name
    if ($criticalNames -contains $plain) {
        Write-Output ('Result: refused by the list of names. {0} is one of Windows'' own critical processes, which this script never ends. Nothing was ended.' -f $plain)
        exit 1
    }
    if ($antivirusNames -contains $plain) {
        Write-Output ('Result: refused by the list of names. {0} is part of Microsoft Defender, and no built-in script turns protection off. Nothing was ended.' -f $plain)
        exit 1
    }
}

# Only these properties are asked for. The command line is not among them: it can hold passwords.
$wanted = 'ProcessId', 'ParentProcessId', 'Name', 'CreationDate', 'SessionId', 'WorkingSetSize', 'ExecutablePath'
$all = @(Get-CimInstance -ClassName Win32_Process -Property $wanted)
$byId = @{}
foreach ($process in $all) { $byId[[int]$process.ProcessId] = $process }

if ($Name) {
    $targets = @($all | Where-Object { $_.Name -and (Get-PlainName $_.Name) -eq $plain } | Sort-Object -Property ProcessId)
    $asked = 'named {0}' -f $plain
} else {
    $targets = @($all | Where-Object { [int]$_.ProcessId -eq $Id })
    $asked = 'with the ID {0}' -f $Id
}
if ($targets.Count -eq 0) {
    Write-Output ('Result: no process {0} is running. Nothing was ended.' -f $asked)
    exit 0
}

# What runs this script: its own process and every process above it up to the agent, and their console hosts.
$own = @{}
$current = $byId[[int]$PID]
while ($null -ne $current -and -not $own.ContainsKey([int]$current.ProcessId)) {
    $own[[int]$current.ProcessId] = $true
    $parent = $byId[[int]$current.ParentProcessId]
    # A parent that started after its child is another process that got the number later.
    if ($null -eq $parent -or ($parent.CreationDate -and $current.CreationDate -and $parent.CreationDate -gt $current.CreationDate)) { break }
    $current = $parent
}
foreach ($process in $all) {
    if ($process.Name -eq 'conhost.exe' -and $own.ContainsKey([int]$process.ParentProcessId)) { $own[[int]$process.ProcessId] = $true }
}

# The services each process runs.
$services = @{}
foreach ($service in @(Get-CimInstance -ClassName Win32_Service -Filter 'ProcessId > 0' -Property Name, ProcessId, State, AcceptStop)) {
    $key = [int]$service.ProcessId
    if (-not $services.ContainsKey($key)) { $services[$key] = @() }
    $services[$key] += $service
}

function Get-ServicesOf {
    # The services a process runs; none for most processes.
    param([int]$ProcessId)
    if ($services.ContainsKey($ProcessId)) { return $services[$ProcessId] }
    @()
}

function Get-Refusal {
    # Why this script does not end the process, or nothing when it may. Each answer names the guard that applied.
    param($Process)
    $number = [int]$Process.ProcessId
    $plainName = Get-PlainName ([string]$Process.Name)
    if ($number -eq 0 -or $number -eq 4 -or $criticalNames -contains $plainName) {
        return 'the list of names: it is one of Windows'' own critical processes'
    }
    if ($antivirusNames -contains $plainName) {
        return 'the list of names: it is part of Microsoft Defender, and no built-in script turns protection off'
    }
    $runs = @(Get-ServicesOf -ProcessId $number)
    foreach ($service in $runs) {
        if ($agentServices -contains $service.Name) {
            return ('the agent guard: it runs the service {0}, part of the EasyRMM agent' -f $service.Name)
        }
        if ($protectionServices -contains $service.Name) {
            return ('the service guard: it runs the service {0}, which is part of the computer''s protection' -f $service.Name)
        }
    }
    foreach ($service in $runs) {
        if ($service.State -eq 'Running' -and -not $service.AcceptStop) {
            return ('the service guard: it runs the service {0}, which Windows does not allow to be stopped' -f $service.Name)
        }
    }
    if ($own.ContainsKey($number)) {
        return 'the agent guard: it is this script itself or what runs it'
    }
    $path = [string]$Process.ExecutablePath
    foreach ($folder in $agentFolders) {
        if ($path -and $path.StartsWith($folder, [StringComparison]::OrdinalIgnoreCase)) {
            return 'the agent guard: it is one of the EasyRMM agent''s own programs'
        }
    }
    ''
}

$allowed = @()
$refused = @()
$ownRefused = 0
$rows = @(foreach ($process in $targets) {
        $refusal = Get-Refusal -Process $process
        if ($refusal) {
            $refused += $process
            if ($own.ContainsKey([int]$process.ProcessId)) { $ownRefused++ }
        } else {
            $allowed += $process
        }
        [pscustomobject]@{
            PID         = $process.ProcessId
            Name        = $process.Name
            Session     = $process.SessionId
            Started     = if ($process.CreationDate) { $process.CreationDate.ToString('yyyy-MM-dd HH:mm') } else { '' }
            'Memory MB' = [math]::Round($process.WorkingSetSize / 1MB, 1)
            Services    = (@(Get-ServicesOf -ProcessId ([int]$process.ProcessId) | ForEach-Object { $_.Name }) -join ', ')
            'Left alone because of' = $refusal
        }
    })
Write-Table $rows
Write-Output ''

if ($allowed.Count -eq 0) {
    $why = ($rows | ForEach-Object { $_.'Left alone because of' } | Sort-Object -Unique) -join '; '
    $hint = if ($why -like '*agent guard*') { ' To restart the agent, use the Repair button on the device''s page in the console.' } else { '' }
    Write-Output ('Result: refused by {0}. Nothing was ended.{1}' -f $why, $hint)
    exit 1
}

$ids = ($allowed | ForEach-Object { $_.ProcessId }) -join ', '
$count = if ($allowed.Count -eq 1) { '1 process' } else { '{0} processes' -f $allowed.Count }
$left = if ($refused.Count -gt 0) { ' {0} left alone: the table says why.' -f $refused.Count } else { '' }
[void]$script:Answered.Set()
if (-not $PSCmdlet.ShouldProcess(('{0} {1} (process ID {2})' -f $count, $asked, $ids), 'end')) {
    Write-Output ('Result: nothing was changed (dry run). {0} {1} would be ended (process ID {2}).{3}' -f $count, $asked, $ids, $left)
    exit 0
}

$failed = @()
foreach ($process in $allowed) {
    $filter = 'ProcessId = {0}' -f [int]$process.ProcessId
    try {
        # Windows gives a process ID to a new process once the old one has ended: look again before the end.
        $now = Get-CimInstance -ClassName Win32_Process -Filter $filter -Property ProcessId, Name, CreationDate
        if ($null -eq $now -or $now.Name -ne $process.Name -or $now.CreationDate -ne $process.CreationDate) {
            Write-Output ('Process {0} had already ended.' -f $process.ProcessId)
            continue
        }
        Stop-Process -Id ([int]$process.ProcessId) -Force
    } catch {
        Write-Output ('Process {0} was NOT ended: {1}' -f $process.ProcessId, $_.Exception.Message.Trim())
        $failed += $process.ProcessId
        continue
    }
    # A process that is ended is gone within moments; ten seconds is ample.
    $deadline = (Get-Date).AddSeconds(10)
    do {
        Start-Sleep -Milliseconds 300
        $now = Get-CimInstance -ClassName Win32_Process -Filter $filter -Property ProcessId, CreationDate
        $gone = $null -eq $now -or $now.CreationDate -ne $process.CreationDate
    } while (-not $gone -and (Get-Date) -lt $deadline)
    if ($gone) {
        Write-Output ('Ended: {0} (process ID {1})' -f $process.Name, $process.ProcessId)
    } else {
        Write-Output ('Process {0} was asked to end and is still there after 10 seconds.' -f $process.ProcessId)
        $failed += $process.ProcessId
    }
}

Write-Output ''
$ended = $allowed.Count - $failed.Count
$was = if ($allowed.Count -eq 1) { 'was' } else { 'were' }
if ($failed.Count -gt 0) {
    Write-Output ('Result: only {0} of {1} {2} ended; process ID {3} did not end.{4}' -f $ended, $count, $asked, ($failed -join ', '), $left)
    exit 1
}
if ($refused.Count -gt $ownRefused) {
    Write-Output ('Result: {0} {1} {2} ended, and {3} left alone: the table says why.' -f $count, $asked, $was, $refused.Count)
    exit 1
}
Write-Output ('Result: {0} {1} {2} ended.{3}' -f $count, $asked, $was, $left)
exit 0
