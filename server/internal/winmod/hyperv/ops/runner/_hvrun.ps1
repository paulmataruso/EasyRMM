# The Hyper-V runner (ADR-0099 section 1b.5, docs/notes/hyperv-safety-contract.md). It runs on the host, as SYSTEM, from a scheduled task, and
# it only watches: it starts a step, writes the job's ID, and reads the job by ID. Anything that takes time runs in a work task.
#
# Rules it keeps, and the proofs that show them (scripts/ci/test-hyperv-runner.ps1):
#   * A boot is an interruption. The runner starts nothing after one.
#   * A runner that found an entry its predecessor had acknowledged, between steps, marks it interrupted and starts nothing.
#   * A job that vanished, or ended while no runner watched, is never "done": the step is interrupted.
#   * A writing step is done only when this runner saw its job at JobState 7 with ErrorCode 0.
#   * The runner never cancels a job, and never moves an entry out of interrupted: only op_resume and op_rollback do.
#
# This file holds function definitions only. gen.sh puts hvlib's functions in front of it and one line after it, and the whole text is
# pinned by SHA-256 in the task's command. Calls to the functions of a steps file go through Invoke-StepFunction.
#
# The steps file of a package (<package>-steps-<sha8>.psm1) defines, for a sequence of kind K and a step N (names as in contract section 6.6):
#   Invoke-Step-K-N  $E $Step     starts the step. Returns {skip, done, jobId, jobKind, work}; a refusal is Stop-With.
#   Test-Step-K-N    $E $Step     says 'done', 'running', 'failed' or 'notdone' without changing anything: it checks the effect.
#   Find-Step-K-N    $E $Step     the ID of the step's own job when the journal lost it (a Resume of a step that had started one), or $null.
#                                  The runner then watches that job by its ID instead of starting the step again (Find-MigrationJob, hvlib).
#   Read-Job-K-N     $E $Step     for a step whose job is not a Hyper-V or BITS job (jobKind cluster): the job as Read-JobInfo shapes it.
#   Get-Progress-K-N $E $Step     for an await step: {bytes, total} of what has arrived so far; growth is progress and keeps the hold live.
#                                  {alive: true} says the work goes on with nothing new to count: progress moves once a minute then.
#   Undo-<rollback>  $E $Step $Ids  what a step's rollback name says; Ids is the server's _registeredVmIds.
#   Work-K-N         $E $Step     the long part, run in a work task. Returns a hashtable of results.
#   Get-Safe-K       $E           {code, text}: where the operation is safely paused, in plain English.
#
# An await step (a step defined with await, ADR-0115 section 1.2: the receive half of a move between two hosts) starts no job and no
# work. Its Invoke function is optional; the runner asks its Test function every pass until it says done (or failed), and reads its
# Get-Progress function for growth. Nothing ends the wait but its effect, a failure, op_pair_end (the server's release, ops/src/lib.txt),
# a boot or a stopped runner (interrupted, as for any step).

function Get-RunnerSeconds { return 5 }

# ---- calling a function of a steps file by name ----
function Invoke-StepFunction([string]$Name, $E, $Step, $Extra) {
    $cmd = Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { return $null }
    $out = @($cmd.ScriptBlock.Invoke($E, $Step, $Extra))
    if ($out.Count -eq 0) { return $null }
    $last = $out[$out.Count - 1]
    # a hashtable or a string comes back wrapped; a [pscustomobject] must stay as it is (its BaseObject has no properties)
    if ($last -is [System.Management.Automation.PSObject]) {
        $base = $last.psobject.BaseObject
        if ($base -isnot [System.Management.Automation.PSCustomObject]) { return $base }
    }
    return $last
}
function Test-StepFunction([string]$Name) {
    return ($null -ne (Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue))
}
# {code, message} of an exception raised by Stop-With (it wraps through Invoke into other exceptions), or a generic one.
function ConvertTo-StopError($Err) {
    $text = ''
    $ex = $Err.Exception
    while ($null -ne $ex) { $text += ' ' + $ex.Message; $ex = $ex.InnerException }
    $m = [regex]::Match($text, 'EASYRMM-STOP:([a-z][a-z0-9_]{0,39}):([^"]*)')
    if ($m.Success) { return [pscustomobject]@{ code = $m.Groups[1].Value; message = $m.Groups[2].Value.Trim() } }
    $msg = [string]$Err.Exception.Message
    # An address in an error of a cmdlet is never shown (a download's source may carry a token): any one is replaced before the text is kept.
    $msg = [regex]::Replace($msg, '(?i)\b[a-z][a-z0-9+.-]{1,9}://\S+', '(address hidden)')
    if ($msg.Length -gt 400) { $msg = $msg.Substring(0, 400) }
    return [pscustomobject]@{ code = 'command_failed'; message = $msg }
}
function Get-StepsModulePath($E) {
    $sha = [string]$E.stepsSha
    if ($sha.Length -lt 8) { return $null }
    $tail = '-steps-' + $sha.Substring(0, 8) + '.psm1'
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-RunnerFolder) -File -ErrorAction SilentlyContinue)) {
        if ($f.Name.EndsWith($tail, [StringComparison]::Ordinal)) { return $f.FullName }
    }
    return $null
}
# Loads the steps file an entry runs on, after its SHA-256 matched the entry's. $false when it is not there or was changed.
function Import-StepsFor($E) {
    $path = Get-StepsModulePath $E
    if ($null -eq $path) { return $false }
    $text = [System.IO.File]::ReadAllText($path, (New-Object System.Text.UTF8Encoding($false)))
    if ((Get-Sha256Text $text) -ne [string]$E.stepsSha) { return $false }
    Import-Module -Name $path -Force -Global -DisableNameChecking
    return $true
}

# ---- entry changes (every one is read again under the mutex, so a request that came in meanwhile is never overwritten) ----
function Get-EntryOpen($E) { return ([string]$E.state -eq 'starting' -or [string]$E.state -eq 'running') }
function Update-EntryPercent($E) {
    $steps = @($E.steps)
    if ($steps.Count -eq 0) { return }
    $sum = 0
    foreach ($s in $steps) {
        if ([string]$s.state -eq 'done' -or [string]$s.state -eq 'skipped') { $sum += 100 } elseif ([string]$s.state -eq 'running') { $sum += [int]$s.percent }
    }
    Set-Prop $E 'percent' ([int][math]::Floor($sum / $steps.Count))
}
function Set-EntrySafe($E, $Safe) {
    if ($null -eq $Safe) { return }
    Set-Prop $E 'safeState' ([pscustomobject][ordered]@{ code = [string]$Safe.code; text = [string]$Safe.text })
}
function Get-DefaultSafe($E, $Step) {
    return [pscustomobject]@{
        code = ([string]$E.kind + '.' + [string]$Step.name)
        text = ('The operation is paused at the step "' + [string]$Step.title + '". Resume continues it; Roll back undoes what it did.')
    }
}
# The place where the operation is safely paused now, from the steps file when it says, else generic.
function Update-EntrySafe($E, $Step) {
    $safe = $null
    $name = 'Get-Safe-' + [string]$E.kind
    if (Test-StepFunction $name) {
        try { $safe = Invoke-StepFunction $name $E $Step $null } catch { $safe = $null }
    }
    if ($null -eq $safe) { $safe = Get-DefaultSafe $E $Step }
    Set-EntrySafe $E $safe
}
# Saves the entry only if it is still the one this pass read: a request (Resume, Close) that changed it meanwhile wins. $true when saved.
function Save-RunnerEntry($E, [bool]$Progress) {
    $mx = Lock-OpJournal
    try {
        $now = Read-OpEntry ([string]$E.opId)
        if ($null -eq $now -or [int]$now.revision -ne [int]$E.revision -or [int]$now.epoch -ne [int]$E.epoch) { return $false }
        Set-Prop $E 'runner' ([pscustomobject][ordered]@{ pid = $PID; startedAt = (ConvertTo-TimeText ([System.Diagnostics.Process]::GetCurrentProcess().StartTime)) })
        $null = Write-OpEntry $E
        if ($Progress -and (Test-OpSubKey ('Hold\' + [string]$E.opId))) { Set-HostHoldFields ([string]$E.opId) @{ lastProgressAt = [string]$E.lastProgressAt } }
    } finally { Unlock-OpJournal $mx }
    return $true
}
# What each output of a finished operation really is now: a planned VM became the registered one (promoted) or is gone, a file, a folder or
# a download job that is not there is gone, and the rest of what was planned exists. A share is not asked: what was written there exists.
function Set-OutputEndStates($E) {
    $vms = @(@($E.outputs) | Where-Object { [string]$_.kind -eq 'vm' } | ForEach-Object { [string]$_.value })
    foreach ($o in @($E.outputs)) {
        $state = [string]$o.state
        if ($state -ne 'planned' -and $state -ne 'exists') { continue }
        $k = [string]$o.kind
        $v = [string]$o.value
        $there = $true
        if ($k -eq 'plannedVm') { Set-Prop $o 'state' $(if ($vms -contains $v) { 'promoted' } else { 'gone' }); continue }
        if (@('file', 'folder', 'stagingFolder', 'stagedFile', 'madeFolder') -contains $k -and -not $v.StartsWith('\\')) { $there = Test-Path -LiteralPath $v }
        elseif ($k -eq 'bitsJob') { $there = ($null -ne (Get-BitsJobById $v)) }
        Set-Prop $o 'state' $(if ($there) { 'exists' } else { 'gone' })
    }
}
# An open entry ended (succeeded, failed, canceled, rolled_back): its end time, and its hold goes.
function Set-EntryEnded($E, [string]$State) {
    Set-Prop $E 'state' $State
    Set-Prop $E 'endedAt' (Get-NowText)
    Set-Prop $E 'percent' $(if ($State -eq 'succeeded') { 100 } else { [int]$E.percent })
    if ($State -eq 'succeeded') { try { Set-OutputEndStates $E } catch { $null = $_ } }
    # A folder the request had made goes again, while it is empty.
    if ($State -ne 'succeeded') { try { Remove-MadeFolders $E } catch { $null = $_ } }
    $mx = Lock-OpJournal
    try {
        $now = Read-OpEntry ([string]$E.opId)
        if ($null -ne $now -and [int]$now.epoch -eq [int]$E.epoch -and [int]$now.revision -eq [int]$E.revision) {
            $null = Write-OpEntry $E
            Remove-HostHold ([string]$E.opId)
        }
    } finally { Unlock-OpJournal $mx }
}
# The entry is interrupted: the runner starts nothing more for it. Its hold lasts to the ceiling, not to a stall (contract 3.3). The
# steps that were starting or running are interrupted too. It reads the entry again first, and leaves one a request has taken.
function Set-EntryInterrupted([string]$OpId, [string]$Code, [string]$Message) {
    $mx = Lock-OpJournal
    try {
        $E = Read-OpEntry $OpId
        if ($null -eq $E -or -not (Get-EntryOpen $E)) { return }
        # The steps file says where the operation is safely paused; without it the text is generic.
        try { $null = Import-StepsFor $E } catch { $null = $_ }
        foreach ($s in @($E.steps)) {
            if ([string]$s.state -eq 'starting' -or [string]$s.state -eq 'running') {
                Set-Prop $s 'state' 'interrupted'
                Set-Prop $s 'error' ([pscustomobject][ordered]@{ code = $Code; message = $Message })
            }
        }
        Set-Prop $E 'state' 'interrupted'
        Set-Prop $E 'error' ([pscustomobject][ordered]@{ code = $Code; message = $Message })
        Set-Prop $E 'lastProgressAt' (Get-NowText)
        foreach ($s in @($E.steps)) { if ([string]$s.state -eq 'interrupted') { Update-EntrySafe $E $s; break } }
        # the hold first: anyone who sees the entry interrupted finds the hold already at its ceiling (a reader takes no lock)
        if (Test-OpSubKey ('Hold\' + $OpId)) {
            $h = Read-OpJson ('Hold\' + $OpId) 'hold'
            if ($null -ne $h) { Set-HostHoldFields $OpId @{ stalledLimitSeconds = $h.ceilingSeconds; lastProgressAt = [string]$E.lastProgressAt } }
        }
        $null = Write-OpEntry $E
    } finally { Unlock-OpJournal $mx }
}

# ---- a process the entry names is still the one that wrote it (an inline operation, such as vm_delete, has no runner) ----
function Test-OwnerAlive($E) {
    $r = Get-Prop $E 'runner'
    if ($null -eq $r) { return $false }
    $procId = [int](Get-Prop $r 'pid')
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $false }
    $started = ConvertTo-UtcTime (Get-Prop $r 'startedAt')
    if ($null -eq $started) { return $true }
    return ([math]::Abs(($p.StartTime.ToUniversalTime() - $started).TotalSeconds) -lt 5)
}

# ---- at start: a boot, or a runner that stopped, interrupts every open entry; nothing is started ----
function Invoke-StartupScan {
    $boot = Get-HostBootTime
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $e = $null
        try { $e = Read-OpEntry $id } catch { $e = $null }
        if ($null -eq $e -or -not (Get-EntryOpen $e)) { continue }
        $written = ConvertTo-UtcTime (Get-Prop $e 'bootTime')
        $rebooted = ($null -ne $written -and $boot -gt $written.AddSeconds(30))
        if ($rebooted) { Set-EntryInterrupted $id 'host_restarted' 'The host restarted. Nothing was started again.'; continue }
        if ($null -ne (Get-Prop $e 'inline')) {
            if (-not (Test-OwnerAlive $e)) { Set-EntryInterrupted $id 'runner_stopped' 'The script that ran this operation stopped before it ended.' }
            continue
        }
        if ($null -ne $e.ackAt) { Set-EntryInterrupted $id 'runner_stopped' 'The runner stopped while this operation was between steps. Nothing was started again.' }
    }
}

# Up to 5 minutes for the Virtual Machine Management service (and the cluster service on a node) to run: no check is made before.
function Wait-HyperVServices {
    $until = [datetime]::UtcNow.AddMinutes(5)
    while ([datetime]::UtcNow -lt $until) {
        $ok = $true
        foreach ($n in @('vmms', 'ClusSvc')) {
            $s = Get-Service -Name $n -ErrorAction SilentlyContinue
            if ($null -ne $s -and [string]$s.StartType -ne 'Disabled' -and [int]$s.Status -ne 4) { $ok = $false }
        }
        if ($ok) { return $true }
        Start-Sleep -Seconds 5
    }
    return $false
}

# ---- a step ----
function Complete-Step($E, $Step) {
    foreach ($i in @($Step.outputs)) {
        $o = @($E.outputs)[[int]$i]
        if ([string]$o.state -eq 'planned') { Set-Prop $o 'state' 'exists' }
    }
    $null = Set-OpStep $E ([int]$Step.index) @{ state = 'done'; endedAt = (Get-NowText); percent = 100 }
    Update-EntryPercent $E
    $next = @($E.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
    if ($next.Count -gt 0) { Update-EntrySafe $E $next[0] }
}
function Stop-StepFailed($E, $Step, [string]$Code, [string]$Message) {
    $err = [pscustomobject][ordered]@{ code = $Code; message = $Message }
    $null = Set-OpStep $E ([int]$Step.index) @{ state = 'failed'; endedAt = (Get-NowText); error = $err }
    Set-Prop $E 'error' $err
    if ([string]$Step.onFail -eq 'end') {
        $state = 'failed'
        if ($Code -eq 'canceled') { $state = 'canceled' }
        $null = Save-RunnerEntry $E $true
        Set-EntryEnded $E $state
        return
    }
    # The entry stays open and interrupted: Resume or Roll back decide, and the hold lasts to its ceiling.
    $null = Save-RunnerEntry $E $true
    Set-EntryInterrupted ([string]$E.opId) $Code $Message
}
function Test-StepAwait($Step) { return ((Get-Prop $Step 'await') -eq $true) }
function Start-Step($E, $Step) {
    $kind = [string]$E.kind
    $fn = 'Invoke-Step-' + $kind + '-' + [string]$Step.name
    $test = 'Test-Step-' + $kind + '-' + [string]$Step.name
    $await = Test-StepAwait $Step
    # An await step is its Test function; any other step is its Invoke function.
    if (($await -and -not (Test-StepFunction $test)) -or (-not $await -and -not (Test-StepFunction $fn))) { Stop-StepFailed $E $Step 'not_supported' 'This version of the runner has no such step.'; return }
    # A step that is started again (after a Resume) first asks whether its effect is already there, and then whether the job it had started
    # is still there under an ID the journal lost: that job is watched, and the step is not started a second time.
    if ([int]$Step.attempt -gt 1) {
        if (Test-StepFunction $test) {
            $seen = Invoke-StepFunction $test $E $Step $null
            if ([string]$seen -eq 'done') { Complete-Step $E $Step; $null = Save-RunnerEntry $E $true; return }
        }
        $find = 'Find-Step-' + $kind + '-' + [string]$Step.name
        if (-not $await -and (Test-StepFunction $find)) {
            $lost = ''
            try { $lost = [string](Invoke-StepFunction $find $E $Step $null) } catch { $lost = '' }
            if ($lost -ne '') {
                # Attached: the ID is written, flushed, before the step is called running, as for a job the step started itself.
                $lostKind = 'vmms'
                if (Test-StepFunction ('Read-Job-' + $kind + '-' + [string]$Step.name)) { $lostKind = 'cluster' }
                $null = Set-OpStep $E ([int]$Step.index) @{ state = 'starting'; error = $null; jobId = $lost; jobKind = $lostKind; attached = $true }
                Update-EntrySafe $E $Step
                if (-not (Save-RunnerEntry $E $true)) { return }
                $null = Set-OpStep $E ([int]$Step.index) @{ state = 'running'; startedAt = (Get-NowText) }
                $null = Save-RunnerEntry $E $true
                return
            }
        }
    }
    $null = Set-OpStep $E ([int]$Step.index) @{ state = 'starting'; startingAt = (Get-NowText); error = $null }
    if ($null -eq $E.startedAt) { Set-Prop $E 'startedAt' (Get-NowText) }
    Update-EntrySafe $E $Step
    if (-not (Save-RunnerEntry $E $true)) { return }
    $r = $null
    if (Test-StepFunction $fn) {
        try { $r = Invoke-StepFunction $fn $E $Step $null } catch {
            $why = ConvertTo-StopError $_
            Stop-StepFailed $E $Step $why.code $why.message
            return
        }
    }
    if ($await -and $null -ne $r -and ([string](Get-Field $r 'jobId') -ne '' -or $null -ne (Get-Field $r 'work'))) {
        Stop-StepFailed $E $Step 'not_supported' 'A waiting step starts no job.'
        return
    }
    if ($null -ne $r -and (Get-Field $r 'skip') -eq $true) {
        $null = Set-OpStep $E ([int]$Step.index) @{ state = 'skipped'; endedAt = (Get-NowText) }
        Update-EntryPercent $E
        $null = Save-RunnerEntry $E $true
        return
    }
    $jobId = ''
    if ($null -ne $r) { $jobId = [string](Get-Field $r 'jobId') }
    $work = $null
    if ($null -ne $r) { $work = Get-Field $r 'work' }
    if ($jobId -ne '') {
        # The job's ID is written, flushed, before the step is called running.
        $jobKind = [string](Get-Field $r 'jobKind')
        if ($jobKind -ne 'bits' -and $jobKind -ne 'cluster') { $jobKind = 'vmms' }
        $null = Set-OpStep $E ([int]$Step.index) @{ jobId = $jobId; jobKind = $jobKind }
        if (-not (Save-RunnerEntry $E $false)) { return }
    }
    $null = Set-OpStep $E ([int]$Step.index) @{ state = 'running'; startedAt = (Get-NowText) }
    if ($null -ne $work) { Start-WorkTask $E $Step }
    if ($jobId -eq '' -and $null -eq $work -and $null -ne $r -and (Get-Field $r 'done') -eq $true) { Complete-Step $E $Step }
    $null = Save-RunnerEntry $E $true
}

# ---- work tasks: the long part of a step (a hash, a list check) runs in a task of its own, and the loop only watches it ----
function Get-WorkTaskName([string]$OpId, [int]$Index) { return ('EasyRMM Hyper-V work ' + $OpId + ' ' + [string]$Index) }
function Start-WorkTask($E, $Step) {
    $name = Get-WorkTaskName ([string]$E.opId) ([int]$Step.index)
    $prefix = "`$HvMode='work';`$HvOp='" + [string]$E.opId + "';`$HvStep=" + [string]$Step.index + ';'
    Register-OpTask $name (Get-RunnerCommand (Get-RunnerFolder) $HvRunSha $prefix) $false
    $null = Set-OpStep $E ([int]$Step.index) @{ work = [pscustomobject][ordered]@{ task = $name; startedAt = (Get-NowText); state = 'running' } }
    Start-ScheduledTask -TaskName $name
}
function Remove-WorkTask([string]$Name) {
    try { Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
}
# Runs in the work task: the steps file's Work-K-N function, then the result into the step, under the journal mutex.
function Invoke-OpWork([string]$OpId, [int]$Index) {
    $e = Read-OpEntry $OpId
    if ($null -eq $e -or -not (Import-StepsFor $e)) { return }
    $step = @($e.steps)[$Index]
    $state = 'done'
    $result = $null
    $err = $null
    try { $result = Invoke-StepFunction ('Work-' + [string]$e.kind + '-' + [string]$step.name) $e $step $null } catch {
        $state = 'failed'
        $err = ConvertTo-StopError $_
    }
    $mx = Lock-OpJournal
    try {
        $now = Read-OpEntry $OpId
        if ($null -eq $now) { return }
        $s = @($now.steps)[$Index]
        $w = Get-Prop $s 'work'
        if ($null -eq $w) { return }
        Set-Prop $w 'state' $state
        Set-Prop $s 'workResult' $result
        if ($null -ne $err) { Set-Prop $s 'error' ([pscustomobject][ordered]@{ code = $err.code; message = $err.message }) }
        $null = Write-OpEntry $now
    } finally { Unlock-OpJournal $mx }
}

# ---- watching a running step ----
# BITS says a size it does not know as UInt64.MaxValue, which does not fit a [long]: it is -1 here, never an exception.
function ConvertTo-StepBytes($Value) {
    $u = [uint64]0
    try { $u = [uint64]$Value } catch { return [long]-1 }
    if ($u -gt [uint64][long]::MaxValue) { return [long]-1 }
    return [long]$u
}
# $Facts (a hashtable the caller hands in) gets what the journal's job record does not keep: the BITS state's name and the byte counts.
function Read-StepJob($Step, $Facts = $null) {
    if ([string]$Step.jobKind -eq 'bits') {
        $j = Get-BitsJobById ([string]$Step.jobId)
        if ($null -eq $j) { return [pscustomobject][ordered]@{ found = $false; jobState = 0; percent = 0; errorCode = 0; errorDescription = ''; readAt = (Get-NowText) } }
        # BITS states mapped to the CIM job states the journal keeps: transferred is 7, an error is 10, cancelled is 8.
        $state = 4
        $name = [string]$j.JobState
        if ($name -eq 'Transferred') { $state = 7 } elseif ($name -eq 'Error') { $state = 10 } elseif ($name -eq 'Cancelled') { $state = 8 }
        $got = ConvertTo-StepBytes $j.BytesTransferred
        $total = ConvertTo-StepBytes $j.BytesTotal
        if ($null -ne $Facts) { $Facts['stateName'] = $name; $Facts['bytes'] = $got; $Facts['total'] = $total }
        $pct = 0
        if ($total -gt 0 -and $got -ge 0) { $pct = [int][math]::Min(100, [math]::Floor(100 * [double]$got / [double]$total)) }
        return [pscustomobject][ordered]@{ found = $true; jobState = $state; percent = $pct; errorCode = $(if ($state -eq 10) { 1 } else { 0 }); errorDescription = ''; readAt = (Get-NowText) }
    }
    return (Read-JobInfo ([string]$Step.jobId))
}
# The byte cap of a step's BITS job: opt-in, and only for a step whose steps file has a Get-Cap-<kind>-<step> function. It returns
# {max, code, text, unknownCode, unknownText}. A step without one is watched as before: no cap.
function Get-StepByteCap($E, $Step) {
    $fn = 'Get-Cap-' + [string]$E.kind + '-' + [string]$Step.name
    if (-not (Test-StepFunction $fn)) { return $null }
    $cap = Invoke-StepFunction $fn $E $Step $null
    if ($null -eq $cap -or [long](Get-Prop $cap 'max') -le 0) { return $null }
    return $cap
}
# What the byte counts say against a cap: '' (within it), 'over' (more was fetched, or announced, than the cap) or 'unknown' (bytes are coming and
# the size was never said). The counts are read while the job runs, so a job larger than the cap is stopped, not only found out at its end.
function Get-StepCapVerdict($Facts, $Cap) {
    if ($null -eq $Cap) { return '' }
    $max = [long](Get-Prop $Cap 'max')
    if ([long]$Facts['bytes'] -gt $max -or [long]$Facts['total'] -gt $max) { return 'over' }
    if ([long]$Facts['bytes'] -gt 0 -and [long]$Facts['total'] -lt 0 -and [string]$Facts['stateName'] -eq 'Transferring') { return 'unknown' }
    return ''
}
# The ID list a step's rollback gets (the IDs the journal kept for this operation), or $null.
function Get-StepRollbackIds($E) {
    $raw = Get-OpValue ('Ops\' + [string]$E.opId) 'ids'
    if ($null -ne $raw -and [string]$raw -ne '') { return @(ConvertFrom-Json -InputObject ([string]$raw)) }
    return $null
}
# A BITS job that broke its cap: the job is cancelled by its ID, the step's own rollback removes what it wrote (the partial file), and the step fails with
# the cap's code. A rollback that cannot finish is left for Roll back; the failure is the same.
function Stop-StepOverCap($E, $Step, $Cap, [string]$Verdict) {
    $code = [string](Get-Prop $Cap 'code')
    $text = [string](Get-Prop $Cap 'text')
    if ($Verdict -eq 'unknown') { $code = [string](Get-Prop $Cap 'unknownCode'); $text = [string](Get-Prop $Cap 'unknownText') }
    try {
        $job = Get-BitsJobById ([string]$Step.jobId)
        if ($null -ne $job) { Remove-BitsTransfer -BitsJob $job -ErrorAction Stop }
    } catch { $null = $_ }
    $rb = Get-Prop $Step 'rollback'
    if ($null -ne $rb -and [string]$rb -ne '' -and (Test-StepFunction ('Undo-' + [string]$rb))) {
        try { $null = Invoke-StepFunction ('Undo-' + [string]$rb) $E $Step (Get-StepRollbackIds $E) } catch { $null = $_ }
    }
    Stop-StepFailed $E $Step $code $text
}
# A BITS job that is not going: Suspended (nobody resumes a job nobody suspended) is resumed once; one that stays Suspended, or in a transient error
# (BITS retries by itself), for longer than its grace is a failure of the step, not a wait to the hold's ceiling. Returns $true when the step was stopped.
function Test-StepJobStuck($E, $Step, $Facts) {
    $idx = [int]$Step.index
    $name = [string]$Facts['stateName']
    if ($name -ne 'Suspended' -and $name -ne 'TransientError') {
        if ($null -ne (Get-Prop $Step 'stuckSince')) { $null = Set-OpStep $E $idx @{ stuckSince = $null; stuckState = $null } }
        return $false
    }
    $since = Get-Prop $Step 'stuckSince'
    if ($null -eq $since -or [string](Get-Prop $Step 'stuckState') -ne $name) {
        $null = Set-OpStep $E $idx @{ stuckSince = (Get-NowText); stuckState = $name }
        if ($name -eq 'Suspended') {
            try { $j = Get-BitsJobById ([string]$Step.jobId); if ($null -eq $j) { throw 'The download job was not found.' }; $null = Resume-BitsTransfer -BitsJob $j -Asynchronous -ErrorAction Stop } catch { $null = $_ }
        }
        return $false
    }
    $grace = 120
    if ($name -eq 'TransientError') { $grace = 900 }
    if (([datetime]::UtcNow - (ConvertTo-UtcTime $since)).TotalSeconds -lt $grace) { return $false }
    $what = 'failing and retrying'
    if ($name -eq 'Suspended') { $what = 'suspended' }
    Stop-StepFailed $E $Step 'command_failed' ('The download job has been ' + $what + ' for more than ' + [string][int]($grace / 60) + ' minutes. Resume starts it again; Roll back removes it.')
    return $true
}
function Watch-Step($E, $Step) {
    $idx = [int]$Step.index
    $kind = [string]$E.kind
    $name = [string]$Step.name
    $w = Get-Prop $Step 'work'
    if ($null -ne $w) {
        $wstate = [string](Get-Prop $w 'state')
        if ($wstate -eq 'done') { Remove-WorkTask ([string]$w.task); Complete-Step $E $Step; $null = Save-RunnerEntry $E $true; return }
        if ($wstate -eq 'failed') {
            Remove-WorkTask ([string]$w.task)
            $why = Get-Prop $Step 'error'
            Stop-StepFailed $E $Step ([string](Get-Prop $why 'code')) ([string](Get-Prop $why 'message'))
            return
        }
        $t = Get-ScheduledTask -TaskName ([string]$w.task) -ErrorAction SilentlyContinue
        $young = (([datetime]::UtcNow - (ConvertTo-UtcTime $w.startedAt)).TotalSeconds -lt 30)
        if (-not $young -and ($null -eq $t -or [string]$t.State -ne 'Running')) { Set-EntryInterrupted ([string]$E.opId) 'work_stopped' 'The work task stopped before it finished. Nothing was started again.' }
        return
    }
    if ([string]$Step.jobId -ne '') {
        $facts = @{}
        # A cluster's move has no job object: the steps file reads the role and answers in a job's shape (kind cluster).
        if ([string]$Step.jobKind -eq 'cluster') { $info = Invoke-StepFunction ('Read-Job-' + $kind + '-' + $name) $E $Step $null } else { $info = Read-StepJob $Step $facts }
        $null = Set-OpStep $E $idx @{ job = $info }
        if (-not $info.found) { Set-EntryInterrupted ([string]$E.opId) 'job_vanished' 'The job cannot be found any more, and was not seen to finish.'; return }
        $state = [int]$info.jobState
        if ([string]$Step.jobKind -eq 'bits' -and $facts.ContainsKey('stateName')) {
            $cap = Get-StepByteCap $E $Step
            $verdict = Get-StepCapVerdict $facts $cap
            if ($verdict -ne '') { Stop-StepOverCap $E $Step $cap $verdict; return }
            if ((Test-JobActive $state) -and (Test-StepJobStuck $E $Step $facts)) { return }
        }
        if (Test-JobActive $state) {
            $progress = Set-OpStep $E $idx @{ percent = [int]$info.percent }
            Update-EntryPercent $E
            $null = Save-RunnerEntry $E $progress
            return
        }
        if ($state -eq 7 -and [int]$info.errorCode -eq 0) { Complete-Step $E $Step; $null = Save-RunnerEntry $E $true; return }
        if ($state -eq 8) { Stop-StepFailed $E $Step 'canceled' 'The job was canceled.'; return }
        $text = [string]$info.errorDescription
        if ($text -eq '') { $text = 'The job ended with Hyper-V error code ' + [string]$info.errorCode + '.' }
        Stop-StepFailed $E $Step 'command_failed' $text
        return
    }
    # A step with no job: ask for its effect.
    $seen = Invoke-StepFunction ('Test-Step-' + $kind + '-' + $name) $E $Step $null
    if ([string]$seen -eq 'done') { Complete-Step $E $Step; $null = Save-RunnerEntry $E $true; return }
    if ([string]$seen -eq 'failed') { Stop-StepFailed $E $Step 'command_failed' 'The step did not have the effect it should.'; return }
    if (Test-StepAwait $Step) { Update-AwaitProgress $E $Step }
}
# An await step's progress: what has arrived (Get-Progress-K-N), saved only when it grew, so that a long copy keeps the hold live and a
# wait with nothing arriving does not (the hold then stalls, as for any step that makes no progress).
function Update-AwaitProgress($E, $Step) {
    $fn = 'Get-Progress-' + [string]$E.kind + '-' + [string]$Step.name
    if (-not (Test-StepFunction $fn)) { return }
    $got = $null
    try { $got = Invoke-StepFunction $fn $E $Step $null } catch { return }
    if ($null -eq $got) { return }
    $bytes = [long](Get-Field $got 'bytes')
    $total = [long](Get-Field $got 'total')
    $before = [long]-1
    $old = Get-Prop $Step 'progress'
    if ($null -ne $old) { $before = [long](Get-Prop $old 'bytes') }
    if ($bytes -le $before) {
        # Nothing new arrived. A step that says its work is still alive ({alive: true}: a move's memory phase copies no file, ADR-0115
        # W3-3a) moves its progress time once a minute, so the hold does not stall while Hyper-V works.
        if ((Get-Field $got 'alive') -ne $true) { return }
        $at = ConvertTo-UtcTime (Get-Prop $old 'at')
        if ($null -ne $at -and ([datetime]::UtcNow - $at).TotalSeconds -lt 60) { return }
        $bytes = $before
    }
    $pct = 0
    if ($total -gt 0) { $pct = [int][math]::Min(99, [math]::Floor(100 * [double]$bytes / [double]$total)) }
    $null = Set-OpStep $E ([int]$Step.index) @{ progress = [pscustomobject][ordered]@{ bytes = $bytes; total = $total; at = (Get-NowText) }; percent = $pct }
    Update-EntryPercent $E
    $null = Save-RunnerEntry $E $true
}

# ---- rolling back: each touched step's rollback, newest first, from the safe state; nothing is deleted but through Remove-FileSafely ----
function Step-Rollback($E) {
    $steps = @($E.steps)
    $pending = @($steps | Where-Object { [string]$_.state -ne 'pending' -and [string]$_.state -ne 'skipped' -and [string]$_.state -ne 'rolled_back' })
    if ($pending.Count -eq 0) { Set-EntryEnded $E 'rolled_back'; return }
    $step = $pending[$pending.Count - 1]
    $rb = Get-Prop $step 'rollback'
    if ($null -ne $rb -and [string]$rb -ne '') {
        $ids = Get-StepRollbackIds $E
        $name = 'Undo-' + [string]$rb
        if (-not (Test-StepFunction $name)) { Set-EntryInterrupted ([string]$E.opId) 'not_supported' 'This version of the runner cannot undo that step.'; return }
        try { $null = Invoke-StepFunction $name $E $step $ids } catch {
            $why = ConvertTo-StopError $_
            Set-EntryInterrupted ([string]$E.opId) $why.code $why.message
            return
        }
    }
    $null = Set-OpStep $E ([int]$step.index) @{ state = 'rolled_back'; endedAt = (Get-NowText) }
    $null = Save-RunnerEntry $E $true
}

# ---- one pass over one entry ----
function Step-OpEntry($E) {
    if ([string]$E.state -eq 'starting' -and $null -eq $E.ackAt) {
        Set-Prop $E 'ackAt' (Get-NowText)
        Set-Prop $E 'state' 'running'
        if ($null -eq $E.startedAt) { Set-Prop $E 'startedAt' (Get-NowText) }
        if (-not (Save-RunnerEntry $E $false)) { return }
        $E = Read-OpEntry ([string]$E.opId)
    } elseif ([string]$E.state -eq 'running' -and $null -eq $E.ackAt) {
        # A Resume or Roll back set the state and cleared the acknowledgement.
        Set-Prop $E 'ackAt' (Get-NowText)
        if (-not (Save-RunnerEntry $E $false)) { return }
        $E = Read-OpEntry ([string]$E.opId)
    }
    if ($null -eq $E -or [string]$E.state -ne 'running') { return }
    if (-not (Import-StepsFor $E)) {
        Set-EntryInterrupted ([string]$E.opId) 'files_changed' 'The steps file of this operation is missing or was changed. Nothing was started.'
        return
    }
    if ([string]$E.direction -eq 'rollback') { Step-Rollback $E; return }
    $todo = @($E.steps | Where-Object { [string]$_.state -ne 'done' -and [string]$_.state -ne 'skipped' })
    if ($todo.Count -eq 0) { Set-EntryEnded $E 'succeeded'; return }
    $step = $todo[0]
    switch ([string]$step.state) {
        'pending' { Start-Step $E $step }
        'running' { Watch-Step $E $step }
        default { Set-EntryInterrupted ([string]$E.opId) 'runner_stopped' 'A step was left in an unclear state. Nothing was started again.' }
    }
}

# ---- housekeeping: tombstones, old files, a hold whose entry is gone ----
function Invoke-Pruning {
    $mx = Lock-OpJournal
    try {
        $now = [datetime]::UtcNow
        foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
            $e = $null
            try { $e = Read-OpEntry $id } catch { $e = $null }
            if ($null -eq $e -or (Get-EntryOpen $e) -or [string]$e.state -eq 'interrupted') { continue }
            $ended = ConvertTo-UtcTime $e.endedAt
            if ($null -ne $ended -and ($now - $ended).TotalDays -ge 30) {
                New-OpSubKey ('Tombstones\' + $id)
                Set-OpValue ('Tombstones\' + $id) 'tombstone' (ConvertTo-Json -InputObject (New-OpTombstone $e) -Compress -Depth 6)
                Remove-OpSubKey ('Ops\' + $id)
            }
        }
        foreach ($id in @(Get-OpSubKeyNames 'Tombstones')) {
            $t = $null
            try { $t = Read-OpJson ('Tombstones\' + $id) 'tombstone' } catch { $t = $null }
            $ended = $null
            if ($null -ne $t) { $ended = ConvertTo-UtcTime (Get-Prop $t 'endedAt') }
            if ($null -ne $ended -and ($now - $ended).TotalDays -ge 365) { Remove-OpSubKey ('Tombstones\' + $id) }
        }
        foreach ($id in @(Get-OpSubKeyNames 'Hold')) {
            $e = $null
            try { $e = Read-OpEntry $id } catch { $e = $null }
            if ($null -eq $e -or (-not (Get-EntryOpen $e) -and [string]$e.state -ne 'interrupted')) { Remove-HostHold $id }
        }
    } finally { Unlock-OpJournal $mx }
}
# Steps files and older runner files that no open entry and no task names are removed (only through Remove-OwnFile).
function Remove-StaleRunnerFiles([string[]]$KeepSteps) {
    $dir = Get-RunnerFolder
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -match '^hvrun-([0-9a-f]{8})\.ps1$') {
            if ($f.Name -ne ('hvrun-' + ([string]$HvRunSha).Substring(0, 8) + '.ps1')) { $null = Remove-OwnFile $f.FullName }
        } elseif ($f.Name -match '-steps-([0-9a-f]{8})\.psm1$') {
            if (@($KeepSteps) -notcontains $Matches[1]) { $null = Remove-OwnFile $f.FullName }
        }
    }
}
# Nothing of ours is kept once the agent is gone and nothing is open: the tasks, the files, the journal, the holds.
function Invoke-SelfClean {
    if ($null -ne (Get-Service -Name EasyRMMAgent -ErrorAction SilentlyContinue)) { return $false }
    # A trust that has not ended is still to be taken back by its own task (ADR-0115 section 2.3), which needs its record.
    if (@(Get-OpSubKeyNames 'Trust').Count -gt 0) { return $false }
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $e = $null
        try { $e = Read-OpEntry $id } catch { $e = $null }
        if ($null -ne $e -and ((Get-EntryOpen $e) -or [string]$e.state -eq 'interrupted')) { return $false }
    }
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName.StartsWith('EasyRMM Hyper-V ', [StringComparison]::Ordinal) })) { Remove-WorkTask $t.TaskName }
    foreach ($f in @(Get-ChildItem -LiteralPath (Get-RunnerFolder) -File -ErrorAction SilentlyContinue)) { $null = Remove-OwnFile $f.FullName }
    $null = Remove-OwnFile (Get-RunnerFolder)
    Remove-OpRegistry
    return $true
}

# ---- the loop ----
function Write-RunnerInfo {
    $mx = Lock-OpJournal
    try {
        Initialize-OpRegistry
        $info = [pscustomobject][ordered]@{ pid = $PID; startedAt = (Get-NowText); hvrunSha = [string]$HvRunSha; journalVersion = 1 }
        Set-OpValue '' 'Runner' (ConvertTo-Json -InputObject $info -Compress)
    } finally { Unlock-OpJournal $mx }
}
# One pass: every open entry gets one step of work. Returns how many entries are open (running, or waiting to be acknowledged).
function Invoke-RunnerPass($Seen) {
    $open = 0
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $e = $null
        try { $e = Read-OpEntry $id } catch { continue }
        if ($null -eq $e) { continue }
        if ($Seen.ContainsKey($id) -and [int]$e.revision -lt [int]$Seen[$id]) {
            if (Get-EntryOpen $e) { Set-EntryInterrupted $id 'journal_rolled_back' 'The record of this operation went back to an earlier state. Nothing was started again.' }
            continue
        }
        $Seen[$id] = [int]$e.revision
        if (-not (Get-EntryOpen $e)) { continue }
        $open++
        if ($null -ne (Get-Prop $e 'inline')) {
            if (-not (Test-OwnerAlive $e)) { Set-EntryInterrupted $id 'runner_stopped' 'The script that ran this operation stopped before it ended.' }
            continue
        }
        try { Step-OpEntry $e } catch {
            $why = ConvertTo-StopError $_
            Set-EntryInterrupted $id $why.code $why.message
        }
    }
    return $open
}
function Invoke-RunnerBody {
    Write-RunnerInfo
    Invoke-StartupScan
    $null = Wait-HyperVServices
    $seen = @{}
    $idle = 0
    $lastPrune = [datetime]::MinValue
    while ($true) {
        $open = Invoke-RunnerPass $seen
        if (([datetime]::UtcNow - $lastPrune).TotalMinutes -ge 60) {
            Invoke-Pruning
            $keep = @()
            foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
                $e = $null
                try { $e = Read-OpEntry $id } catch { $e = $null }
                if ($null -ne $e -and ((Get-EntryOpen $e) -or [string]$e.state -eq 'interrupted')) { $keep += ([string]$e.stepsSha).Substring(0, [math]::Min(8, ([string]$e.stepsSha).Length)) }
            }
            Remove-StaleRunnerFiles $keep
            $lastPrune = [datetime]::UtcNow
        }
        if ($open -gt 0) { $idle = 0 } else { $idle += (Get-RunnerSeconds) }
        if ($idle -ge 30) {
            Invoke-Pruning
            if (Invoke-SelfClean) { return }
            return
        }
        Start-Sleep -Seconds (Get-RunnerSeconds)
    }
}
function Invoke-OpRunner {
    $mx = New-NamedMutex 'Global\EasyRMM-HyperV-Runner'
    $got = $false
    try { $got = $mx.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { $mx.Dispose(); return }
    try {
        try { Invoke-RunnerBody } catch {
            # The loop's own failure is kept for whoever looks, and the next start of the runner begins with the startup scan.
            try { Set-OpValue '' 'RunnerError' ((Get-NowText) + ' ' + [string]$_.Exception.Message) } catch { $null = $_ }
        }
    } finally {
        try { $mx.ReleaseMutex() } catch { $null = $_ }
        $mx.Dispose()
    }
}
# What the task's command set (Hv variables) says to do: the runner, or one work task.
function Start-HvEntry {
    $mode = Get-Variable -Name HvMode -ValueOnly -ErrorAction SilentlyContinue
    if ([string]$mode -eq 'work') {
        Invoke-OpWork ([string](Get-Variable -Name HvOp -ValueOnly)) ([int](Get-Variable -Name HvStep -ValueOnly))
        return
    }
    Invoke-OpRunner
}
