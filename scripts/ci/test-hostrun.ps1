# Proves hostrun's keep-or-revert (server/internal/winmod/hostrun, plan OWNER1205 section 2.3, package HR) on a Windows computer, through
# the real Task Scheduler as SYSTEM. The module under test is hostrun's own: its runner file is
# server/internal/winmod/hostrun/testdata/test-revert.txt, which puts the text of a file back (gen.sh builds it from the library).
#
# Windows PowerShell 5.1, elevated, on a computer that is a throwaway (the hosted runner). It makes scheduled tasks named
# "EasyRMM change revert ...", the folder %ProgramFiles%\EasyRMM\Change and the key HKLM\SOFTWARE\EasyRMM\Change, and removes them.
#
#   powershell -File scripts/ci/test-hostrun.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$base = Join-Path $repo 'server/internal/winmod/hostrun'
Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'The runner runs in Windows PowerShell 5.1: run this file with powershell.exe.' }

# A computer that already has what this proof makes (a real agent's journal, folder or tasks) is not a throwaway: nothing is changed there.
. (Join-Path $PSScriptRoot 'real-machine-guard.ps1')
$claim = Get-GuardClaim -Keys @('SOFTWARE\EasyRMM\Change') -Folders @('EasyRMM\Change') -Tasks @('EasyRMM change revert *')
if ($claim -ne '') { Write-Host "skipped: $claim"; exit 0 }

$work = Join-Path ([IO.Path]::GetTempPath()) ('hostrun-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $work
# SYSTEM must read and write the files the cases use
& icacls.exe $work /grant '*S-1-5-18:(OI)(CI)F' | Out-Null

# The library as the scripts carry it is prefixed; here it is the plain text, loaded into this process.
function Stop-With($code, $message) { throw "STOP $code $message" }
$libText = [IO.File]::ReadAllText((Join-Path $base 'src/lib.txt')) + "`n" + [IO.File]::ReadAllText((Join-Path $base 'src/change.txt'))
$libFile = Join-Path $work 'lib.ps1'
[IO.File]::WriteAllText($libFile, $libText)
. $libFile

$runText = [IO.File]::ReadAllText((Join-Path $base 'testdata/test-revert.txt')).Replace("`r`n", "`n")
$runSha = Get-Sha256Text $runText

$script:pass = 0
$script:fail = 0
function Check([string]$Name, $Got, $Want) {
    $g = ConvertTo-Json -InputObject $Got -Compress -Depth 6
    $w = ConvertTo-Json -InputObject $Want -Compress -Depth 6
    if ($g -ne $w) { throw "$Name`n    got  $g`n    want $w" }
}
function Case([string]$Name, [scriptblock]$Body) {
    Reset-Change
    try {
        $null = & $Body
        Write-Host "ok   $Name"
        $script:pass++
    } catch {
        Write-Host "FAIL $Name`n    $($_.Exception.Message)"
        $script:fail++
        Show-Change
    }
    Reset-Change
}
function Show-Change {
    foreach ($id in @(Get-HostRunSubKeyNames 'Change' 'Ops')) {
        Write-Host ('    record ' + $id.Substring(0, 8) + ' ' + (Get-HostRunValue 'Change' ('Ops\' + $id) 'entry'))
    }
    foreach ($t in @(Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue)) {
        Write-Host ('    task ' + $t.TaskName + ' ' + $t.State + ' last result ' + (Get-ScheduledTaskInfo -TaskName $t.TaskName).LastTaskResult)
    }
}
# Everything a case may leave: the tasks (stopped first), the key and the folder.
function Reset-Change {
    foreach ($t in @(Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue)) {
        Stop-ScheduledTask -TaskName $t.TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 300
    Remove-HostRunRegistry 'Change'
    $f = Get-HostRunFolder 'Change'
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Recurse -Force -ErrorAction SilentlyContinue }
    # %ProgramFiles%\EasyRMM was made for the folder: the agent tests that follow need a computer without it
    $up = Split-Path -Parent $f
    if ((Test-Path -LiteralPath $up) -and @(Get-ChildItem -LiteralPath $up -Force).Count -eq 0) { Remove-Item -LiteralPath $up -Force -ErrorAction SilentlyContinue }
}
function New-Subject([string]$Tag) {
    $file = Join-Path $work ($Tag + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
    [IO.File]::WriteAllText($file, 'original')
    [IO.File]::WriteAllText($file, 'changed')
    return $file
}
function Install-Test([string]$Id, [int]$Window, $Saved) {
    return (Install-ChangeRevert $Id 'test' 'test_change' $Window $Saved @() $runText $runSha)
}
function New-Saved([string]$File, [hashtable]$Extra = @{}) {
    $o = [ordered]@{ file = $File; before = 'original' }
    foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] }
    return [pscustomobject]$o
}
function Wait-Until([string]$What, [scriptblock]$Cond, [int]$Seconds = 120) {
    # a stopwatch, not the clock: a case sets the computer's clock back, and the time service may set it right again at any moment
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $ok = $false
        try { $ok = [bool](& $Cond) } catch { $ok = $false }
        if ($ok) { return }
        if ($watch.Elapsed.TotalSeconds -ge $Seconds) { throw "timed out waiting for $What" }
        Start-Sleep -Milliseconds 500
    }
}
function Get-State([string]$Id) { return [string](Read-Change $Id).state }
# The watch is the task's running powershell.exe: its command line sets $ChangeOpId to the change's id.
function Get-Watch([string]$Id) {
    return @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like ('*ChangeOpId=''' + $Id + '''*') -and $_.ProcessId -ne $PID })
}
function Test-WatchGone([string]$Id) {
    Wait-Until ('the watch of ' + $Id.Substring(0, 8) + ' to end') { @(Get-Watch $Id).Count -eq 0 } 40
}
function Test-NothingLeft([string]$Id) {
    Test-WatchGone $Id
    Check 'no record' ($null -eq (Read-Change $Id)) $true
    Check 'no current' ([string](Get-HostRunValue 'Change' '' 'current')) ''
    Check 'no task' ($null -eq (Get-OpTask (Get-ChangeTaskName $Id))) $true
    Check 'not busy' (Test-ChangeBusy) $false
}

Case 'folder: made with the protected access list and checked' {
    $file = New-Subject 'a'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file)
    Check 'armed' $r.ok $true
    Check 'state' (Get-HostRunFolderState 'Change') 'ok'
    $acl = Get-Acl -LiteralPath (Get-HostRunFolder 'Change')
    Check 'sddl' (($acl.GetSecurityDescriptorSddlForm('Access') -replace '^D:PAI', 'D:P')) 'D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    Check 'owner' ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -in 'S-1-5-18', 'S-1-5-32-544') $true
    Check 'the runner file is there' (Test-Path -LiteralPath (Join-Path (Get-HostRunFolder 'Change') (Get-ChangeRunnerFile 'test' $runSha))) $true
    $null = Invoke-ChangeKeep $id $null
}

Case 'folder: one that is not ours is refused and nothing is changed' {
    $f = Get-HostRunFolder 'Change'
    $null = New-Item -ItemType Directory -Path $f -Force
    & icacls.exe $f /grant '*S-1-1-0:(OI)(CI)F' | Out-Null   # Everyone: full control
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved (New-Subject 'b'))
    Check 'refused' @($r.ok, $r.code, $r.reason) @($false, 'revert_unavailable', 'folder_acl')
    Check 'folder left alone' (Get-HostRunFolderState 'Change') 'acl'
    Check 'no record' ($null -eq (Read-Change $id)) $true
    Check 'no task' ($null -eq (Get-OpTask (Get-ChangeTaskName $id))) $true
    Check 'not busy' (Test-ChangeBusy) $false
}

Case 'dry run: armed, probed under SYSTEM, one open change per computer' {
    $file = New-Subject 'c'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file)
    Check 'armed' @($r.ok, $r.state) @($true, 'armed')
    $e = Read-Change $id
    Check 'probed' ($null -ne $e.revert.probedAt) $true
    Check 'state' $e.state 'armed'
    Check 'busy' (Test-ChangeBusy) $true
    Check 'current' ([string](Get-HostRunValue 'Change' '' 'current')) $id
    $task = Get-OpTask (Get-ChangeTaskName $id)
    Wait-Until 'the watch to run' { @(Get-Watch $id).Count -ge 1 } 30
    Check 'task is SYSTEM' ([string]$task.Principal.UserId -in 'SYSTEM', 'S-1-5-18', 'NT AUTHORITY\SYSTEM') $true
    Check 'three triggers' @($task.Triggers).Count 3
    # a second change is refused while this one is armed, and a repeated start of the same one is told so
    $r2 = Install-Test ([guid]::NewGuid().ToString()) 600 (New-Saved (New-Subject 'c2'))
    Check 'second refused' @($r2.ok, $r2.code, $r2.reason) @($false, 'revert_pending', $id)
    $r3 = Install-Test $id 600 (New-Saved $file)
    Check 'same opId' @($r3.ok, $r3.code) @($false, 'already_started')
    $st = Get-ChangeStatus $id
    Check 'status' @($st.found, $st.state, $st.module, $st.taskPresent) @($true, 'armed', 'test', $true)
    $null = Invoke-ChangeKeep $id $null
}

Case 'dry run: a restore that could not run is refused and nothing is left' {
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved (New-Subject 'd') @{ noProbe = $true })
    Check 'refused' @($r.ok, $r.code, $r.reason) @($false, 'revert_unavailable', 'probe_failed')
    Test-NothingLeft $id
}

Case 'a runner file that is not what its SHA-256 says is refused' {
    $id = [guid]::NewGuid().ToString()
    $r = Install-ChangeRevert $id 'test' 'x' 600 (New-Saved (New-Subject 'e')) @() ($runText + "`n# changed") $runSha
    Check 'refused' @($r.ok, $r.code, $r.reason) @($false, 'revert_unavailable', 'files_changed')
    Test-NothingLeft $id
}

Case 'a change that is not kept is put back at its deadline (60 seconds)' {
    $file = New-Subject 'f'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 60 (New-Saved $file)
    Check 'armed' $r.ok $true
    Check 'still changed while armed' ([IO.File]::ReadAllText($file)) 'changed'
    Wait-Until 'the revert' { (Get-State $id) -in 'reverted', 'revert_failed' } 240
    $e = Read-Change $id
    Check 'reverted' $e.state 'reverted'
    Check 'the file is back' ([IO.File]::ReadAllText($file)) 'original'
    Check 'result' @($e.revert.result.ok) @($true)
    Check 'by the deadline or the elapsed time' ($e.revert.dueBy -in 'deadline', 'elapsed') $true
    Check 'no longer open' (Test-ChangeBusy) $false
    Check 'current cleared' ([string](Get-HostRunValue 'Change' '' 'current')) ''
    Wait-Until 'the task to go' { $null -eq (Get-OpTask (Get-ChangeTaskName $id)) } 60
    Test-WatchGone $id
    Check 'runner file removed' (Test-Path -LiteralPath (Join-Path (Get-HostRunFolder 'Change') (Get-ChangeRunnerFile 'test' $runSha))) $false
    $k = Invoke-ChangeKeep $id $null
    Check 'a late keep is told' @($k.ok, $k.code) @($false, 'already_reverted')
}

Case 'keep: kept, the task and file go, a second keep answers kept' {
    $file = New-Subject 'g'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file)
    Check 'armed' $r.ok $true
    $k = Invoke-ChangeKeep $id
    Check 'kept' @($k.ok, $k.code) @($true, 'kept')
    Check 'state' (Get-State $id) 'kept'
    Check 'task gone' ($null -eq (Get-OpTask (Get-ChangeTaskName $id))) $true
    Test-WatchGone $id
    Check 'not busy' (Test-ChangeBusy) $false
    Check 'file stays changed' ([IO.File]::ReadAllText($file)) 'changed'
    $k2 = Invoke-ChangeKeep $id
    Check 'second keep' @($k2.ok, $k2.code) @($true, 'kept')
    $rv = Invoke-ChangeRevertNow $id
    Check 'revert now after keep' @($rv.ok, $rv.code) @($false, 'kept')
    Start-Sleep -Seconds 8
    Check 'file still changed' ([IO.File]::ReadAllText($file)) 'changed'
    # a new change can be armed
    $r2 = Install-Test ([guid]::NewGuid().ToString()) 600 (New-Saved $file)
    Check 'a new change after a keep' $r2.ok $true
}

Case 'settled changes the server names are dropped when the next change is armed; an open or failed one never is' {
    $file = New-Subject 'k'
    $kept = [guid]::NewGuid().ToString()
    $reverted = [guid]::NewGuid().ToString()
    $failed = [guid]::NewGuid().ToString()
    $unnamed = [guid]::NewGuid().ToString()
    $null = Install-Test $kept 600 (New-Saved $file)
    Check 'kept' (Invoke-ChangeKeep $kept).code 'kept'
    $null = Install-Test $reverted 600 (New-Saved $file)
    $null = Invoke-ChangeRevertNow $reverted
    Wait-Until 'the revert' { (Get-State $reverted) -in 'reverted', 'revert_failed' } 120
    Check 'reverted' (Get-State $reverted) 'reverted'
    $null = Install-Test $failed 600 (New-Saved $file @{ fail = $true })
    $null = Invoke-ChangeRevertNow $failed
    Wait-Until 'the failed revert' { (Get-State $failed) -in 'reverted', 'revert_failed' } 120
    Check 'revert_failed' (Get-State $failed) 'revert_failed'
    $null = Install-Test $unnamed 600 (New-Saved $file)
    Check 'kept again' (Invoke-ChangeKeep $unnamed).code 'kept'
    $open = [guid]::NewGuid().ToString()
    # the server names all four, and one that is not a change ID; the open change it arms is never named by a server, and is here to be sure
    $r = (Install-ChangeRevert $open 'test' 'test_change' 600 (New-Saved $file) @() $runText $runSha @($kept, $reverted, $failed, $open, 'not-an-id'))
    Check 'armed' $r.ok $true
    Check 'the kept record is gone' ($null -eq (Read-Change $kept)) $true
    Check 'the reverted record is gone' ($null -eq (Read-Change $reverted)) $true
    Check 'a failed revert stays' (Get-State $failed) 'revert_failed'
    Check 'a record not named stays' (Get-State $unnamed) 'kept'
    Check 'the change being made stays' (Get-State $open) 'armed'
}

Case 'revert now: the task puts it back' {
    $file = New-Subject 'h'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file)
    Check 'armed' $r.ok $true
    $rv = Invoke-ChangeRevertNow $id
    Check 'asked' @($rv.ok, $rv.code) @($true, 'reverting')
    Wait-Until 'the revert' { (Get-State $id) -in 'reverted', 'revert_failed' } 120
    Check 'reverted' (Get-State $id) 'reverted'
    Check 'by force' ([string](Read-Change $id).revert.dueBy) 'forced'
    Test-WatchGone $id
    Check 'the file is back' ([IO.File]::ReadAllText($file)) 'original'
}

Case 'a restore that fails ends as revert_failed and frees the computer' {
    $file = New-Subject 'i'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file @{ fail = $true })
    Check 'armed' $r.ok $true
    $null = Invoke-ChangeRevertNow $id
    Wait-Until 'the end' { (Get-State $id) -in 'reverted', 'revert_failed' } 120
    $e = Read-Change $id
    Check 'revert_failed' $e.state 'revert_failed'
    Test-WatchGone $id
    Check 'errors recorded' (@($e.revert.result.errors).Count -ge 1) $true
    Check 'not busy' (Test-ChangeBusy) $false
    Check 'status' (Get-ChangeStatus $id).state 'revert_failed'
}

Case 'keep and the deadline at the same moment: one wins, and the two agree' {
    foreach ($i in 1..3) {
        $file = New-Subject "j$i"
        $id = [guid]::NewGuid().ToString()
        $r = Install-Test $id 20 (New-Saved $file)
        Check 'armed' $r.ok $true
        # the deadline is 20 seconds after arming; keep from just before it to just after it
        $e = Read-Change $id
        $dl = ConvertTo-UtcTime $e.revert.deadlineUtc
        $wait = ($dl - [datetime]::UtcNow).TotalSeconds - 1.0 + ($i - 1) * 1.0
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
        $k = Invoke-ChangeKeep $id $null
        Wait-Until 'an end' { (Get-State $id) -in 'kept', 'reverted', 'revert_failed' } 120
        $final = Get-State $id
        $text = [IO.File]::ReadAllText($file)
        Write-Host "    round $i : keep answered $($k.code); final $final; file $text"
        if ($final -eq 'kept') { Check "round $i kept keeps the change" $text 'changed' }
        else { Check "round $i a revert puts it back" @($final, $text) @('reverted', 'original') }
        Check "round $i nothing open" (Test-ChangeBusy) $false
        Check "round $i keep and state agree" (($k.code -eq 'kept') -eq ($final -eq 'kept')) $true
        Reset-Change
    }
}

Case 'monotonic clock: a deadline that the wall clock has not reached still reverts on the elapsed time' {
    $file = New-Subject 'k'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 45 (New-Saved $file)
    Check 'armed' $r.ok $true
    # what a clock set back by 10 minutes does to the record: the wall deadline is 10 minutes further on
    $mx = Lock-Change
    try {
        $e = Read-Change $id
        $e.revert.deadlineUtc = ConvertTo-TimeText ((ConvertTo-UtcTime $e.revert.deadlineUtc).AddMinutes(10))
        Write-Change $e
    } finally { Unlock-Change $mx }
    Wait-Until 'the revert' { (Get-State $id) -in 'reverted', 'revert_failed' } 180
    Check 'reverted' (Get-State $id) 'reverted'
    Check 'on the elapsed time' ([string](Read-Change $id).revert.dueBy) 'elapsed'
    Check 'the file is back' ([IO.File]::ReadAllText($file)) 'original'
}

Case 'monotonic clock: the computer clock really set back by 10 minutes' {
    $file = New-Subject 'l'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 45 (New-Saved $file)
    Check 'armed' $r.ok $true
    # the clock is put back to the true time afterwards (the start plus the time that passed on a clock nobody sets), not by adding 10
    # minutes, since the computer's own time service may have corrected it already
    $start = [datetime]::UtcNow
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $stepped = $false
    try {
        Set-Date -Adjust (New-TimeSpan -Minutes -10) | Out-Null
        $stepped = $true
        Wait-Until 'the revert' { (Get-State $id) -in 'reverted', 'revert_failed' } 180
    } finally {
        if ($stepped) { Set-Date -Date ($start + $watch.Elapsed).ToLocalTime() | Out-Null }
    }
    Check 'reverted' (Get-State $id) 'reverted'
    Check 'the file is back' ([IO.File]::ReadAllText($file)) 'original'
}

Case 'the monotonic clock is a 64-bit count: no wrap at the 32-bit limits' {
    $freq = [System.Diagnostics.Stopwatch]::Frequency
    $boot = ConvertTo-TimeText (Get-HostBootTime)
    foreach ($at in @([int64]2147483000, [int64]4294967000, [int64]9000000000000)) {
        $e = [pscustomobject]@{ revert = [pscustomobject]@{ tickAtArm = $at; tickFrequency = $freq; bootAtArm = $boot } }
        # five seconds later, across the Int32 and UInt32 limits (or far past them)
        Check "elapsed from $at" (Get-ChangeElapsedMs $e ($at + 5 * $freq)) 5000
        Check "a count that went back ($at) is another start" (Get-ChangeElapsedMs $e ($at - 1)) (-1)
    }
    # a record from another start of the computer is not read as elapsed time
    $other = [pscustomobject]@{ revert = [pscustomobject]@{ tickAtArm = [int64]1; tickFrequency = $freq; bootAtArm = (ConvertTo-TimeText ([datetime]::UtcNow.AddDays(-3))) } }
    Check 'another boot' (Get-ChangeElapsedMs $other 100000000) (-1)
    # the real clock agrees with the stopwatch
    $now = Get-ChangeTick
    Check 'the real clock is 64 bits' ($now -is [int64]) $true
}

Case 'a runner file that was changed is not run: the task ends with exit code 9' {
    $file = New-Subject 'm'
    $id = [guid]::NewGuid().ToString()
    $r = Install-Test $id 600 (New-Saved $file)
    Check 'armed' $r.ok $true
    $name = Get-ChangeTaskName $id
    Stop-ScheduledTask -TaskName $name
    Wait-Until 'the task to stop' { (Get-OpTask $name).State -ne 'Running' } 30
    $path = Join-Path (Get-HostRunFolder 'Change') (Get-ChangeRunnerFile 'test' $runSha)
    $original = [IO.File]::ReadAllText($path)
    [IO.File]::WriteAllText($path, $original + "`n# tampered`n")
    try {
        Start-ScheduledTask -TaskName $name
        Wait-Until 'the task to end' { (Get-OpTask $name).State -ne 'Running' } 60
        Check 'exit 9' (Get-ScheduledTaskInfo -TaskName $name).LastTaskResult 9
        Check 'still armed, nothing reverted' @((Get-State $id), [IO.File]::ReadAllText($file)) @('armed', 'changed')
    } finally { [IO.File]::WriteAllText($path, $original) }
}

Case 'an arm that never finished does not block the computer for good' {
    $file = New-Subject 'n'
    $id = [guid]::NewGuid().ToString()
    Initialize-ChangeRegistry
    $mx = Lock-Change
    try {
        $old = ConvertTo-TimeText ([datetime]::UtcNow.AddMinutes(-3))
        $e = [pscustomobject][ordered]@{ journalVersion = 1; opId = $id; kind = 'change'; action = 'x'; state = 'arming'; revision = 0; bootTime = $null; createdAt = $old; updatedAt = $old; endedAt = $null; error = $null
            revert = [pscustomobject][ordered]@{ module = 'test'; deadlineUtc = $old; windowSeconds = 60; saved = (New-Saved $file); waitServices = @(); runnerFile = 'x.ps1'; runnerSha = $runSha; probeRequested = $true; probedAt = (ConvertTo-TimeText ([datetime]::UtcNow.AddMinutes(-3))) } }
        Write-Change $e
        Set-ChangeCurrent $id
    } finally { Unlock-Change $mx }
    Check 'not busy after two minutes' (Test-ChangeBusy) $false
    $r = Install-Test ([guid]::NewGuid().ToString()) 600 (New-Saved $file)
    Check 'a new change can be armed' $r.ok $true
}

Case 'the hardening copy of the busy test agrees with the library on every state' {
    $mx = Lock-Change
    try { Initialize-ChangeRegistry } finally { Unlock-Change $mx }
    foreach ($row in @(@('armed', $true), @('reverting', $true), @('kept', $false), @('reverted', $false), @('revert_failed', $false))) {
        $id = [guid]::NewGuid().ToString()
        $mx = Lock-Change
        try {
            $e = [pscustomobject][ordered]@{ journalVersion = 1; opId = $id; kind = 'change'; action = 'x'; state = $row[0]; revision = 0; createdAt = (Get-NowText); revert = [pscustomobject]@{} }
            Write-Change $e
            Set-ChangeCurrent $id
        } finally { Unlock-Change $mx }
        Check ('library, ' + $row[0]) (Test-ChangeBusy) $row[1]
        $hard = [IO.File]::ReadAllText((Join-Path $repo 'server/internal/jobs/hardening/windows.ps1'))
        $m = [regex]::Match($hard, '(?ms)^function Test-ChangeBusy \{.*?^\}')
        if (-not $m.Success) { throw 'hardening/windows.ps1 has no Test-ChangeBusy' }
        $hardBusy = [bool](& ([scriptblock]::Create($m.Value + "`nTest-ChangeBusy")))
        Check ('hardening, ' + $row[0]) $hardBusy $row[1]
    }
}

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0 -or $script:pass -lt 10) { exit 1 }
exit 0
