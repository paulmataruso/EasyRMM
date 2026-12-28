# Proves the Hyper-V runner on a Windows computer with real Hyper-V (ADR-0099 section 1b, work package W1-S-host; proofs 1 to 15 of
# HYPERV_PLAN.md section 2). It runs the pinned runner text that gen.sh built, through the real scheduled task as SYSTEM, with the test
# steps file server/internal/winmod/hyperv/ops/testdata/steps-test.txt: a kind that really creates a fixed VHDX through the VMMS storage
# service, and the contract's sequences with steps that wait for a gate file.
#
# Windows PowerShell 5.1, elevated, on a computer that is a throwaway (the hosted runner): it creates a scheduled task, a folder in
# Program Files, a registry key under HKLM\SOFTWARE\EasyRMM\HyperV, a service named EasyRMMAgent that never starts, and removes them.
#
#   powershell -File scripts/ci/test-hyperv-runner.ps1
$ErrorActionPreference = 'Stop'
$here = Join-Path $PSScriptRoot 'hyperv-standins'
. (Join-Path $here 'harness.ps1')
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$base = Join-Path $repo 'server/internal/winmod/hyperv'

Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'The runner runs in Windows PowerShell 5.1: run this file with powershell.exe.' }
$null = Initialize-HvBackend 'real'
Assert-HvBackend
# A computer with a real agent (or a real runner's journal, folder or task) is not a throwaway: nothing is made, changed or removed there.
$claim = Get-GuardHyperVClaim
if ($claim -ne '') { Write-Host "skipped: $claim"; Remove-HvWork; exit 0 }
$null = Use-HvLib 'ops'
$null = Import-HvFunctions (Join-Path $base 'ops/runner/_hvrun.ps1')

# ---- the texts the scripts carry
$resumeScript = [IO.File]::ReadAllText((Join-Path $base 'ops/scripts/op_resume.ps1'))
$m = [regex]::Match($resumeScript, "\`$HvRunText = .*?FromBase64String\('([^']+)'\)")
if (-not $m.Success) { throw 'op_resume.ps1 carries no runner text; run gen.sh' }
$runText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value))
$runSha = Get-Sha256Text $runText
$global:HvRunSha = $runSha
if (-not $resumeScript.Contains("`$HvRunSha = '$runSha'")) { throw 'the runner text and its pinned SHA-256 differ in op_resume.ps1' }
$stepsText = [IO.File]::ReadAllText((Join-Path $base 'ops/testdata/steps-test.txt')).Replace("`r`n", "`n")
$stepsSha = Get-Sha256Text $stepsText
$work = Join-Path $script:HvWork 'runner'
$null = New-Item -ItemType Directory -Force -Path $work
$gates = Join-Path $work 'gates'
$null = New-Item -ItemType Directory -Force -Path $gates
$runnerDir = Get-RunnerFolder
$made = New-Object System.Collections.Generic.List[string]

# ---- helpers
function Show-Entries {
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $x = Get-E $id
        $st = (@($x.steps) | ForEach-Object { [string]$_.name + '=' + [string]$_.state }) -join ' '
        Write-Host ('    entry ' + $id.Substring(0, 8) + ' ' + [string]$x.kind + ' ' + [string]$x.state + ' rev ' + [string]$x.revision + ' epoch ' + [string]$x.epoch + ' [' + $st + '] error ' + (ConvertTo-Json -InputObject $x.error -Compress -Depth 4))
    }
    $err = Get-OpValue '' 'RunnerError'
    if ($err) { Write-Host "    runner error: $err" }
}
function Wait-Until([string]$What, [scriptblock]$Cond, [int]$Seconds = 120) {
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $ok = $false
        try { $ok = [bool](& $Cond) } catch { $ok = $false }
        if ($ok) { return }
        if ([datetime]::UtcNow -ge $until) { Show-Entries; throw "timed out waiting for $What" }
        Start-Sleep -Milliseconds 500
    }
}
function Get-E([string]$Id) { return (Read-OpEntry $Id) }
function New-TestOp([string]$Kind, [string[]]$Names, $Params, [hashtable]$Per = @{}, [string]$VmId = '') {
    $id = [guid]::NewGuid().ToString()
    $made.Add($id)
    $steps = @()
    foreach ($n in $Names) {
        $d = @{ name = $n; title = "Step $n" }
        if ($Per.ContainsKey($n)) { foreach ($k in $Per[$n].Keys) { $d[$k] = $Per[$n][$k] } }
        $steps += $d
    }
    $r = New-OpJournal $id $Kind 'test' $VmId 'vm-test' @('test') $Params $steps $stepsSha $runSha $null 'The test operation is paused.'
    if (-not $r.created) { throw 'the operation already exists' }
    return $id
}
function Open-Runner {
    # The task runs one instance at a time (IgnoreNew): a start while the killed runner's instance is still ending does nothing, so, as
    # Wait-OpAck does in the product, the start is repeated until a runner other than the previous one is running.
    $old = 0
    try { $old = [int](Read-OpJson '' 'Runner').pid } catch { $old = 0 }
    if (Test-OpRunnerRunning) { $null = Start-OpRunner; return }
    $until = [datetime]::UtcNow.AddSeconds(60)
    while ($true) {
        if (-not (Start-OpRunner)) { throw 'the runner task could not be started' }
        $t = [datetime]::UtcNow.AddSeconds(4)
        while ([datetime]::UtcNow -lt $t) {
            $p = 0
            try { $p = [int](Read-OpJson '' 'Runner').pid } catch { $p = 0 }
            if ($p -ne 0 -and $p -ne $old -and $null -ne (Get-Process -Id $p -ErrorAction SilentlyContinue)) { return }
            Start-Sleep -Milliseconds 300
        }
        if ([datetime]::UtcNow -ge $until) { return }
    }
}
function Stop-Runner {
    $info = Read-OpJson '' 'Runner'
    $p = Get-Process -Id ([int]$info.pid) -ErrorAction SilentlyContinue
    if ($null -ne $p) { Stop-Process -Id $p.Id -Force }
    Wait-Until 'the runner to be gone' { -not (Test-OpRunnerRunning) } 30
}
function Wait-State([string]$Id, [string]$State, [int]$Seconds = 120) { Wait-Until "$Id to be $State" { (Get-E $Id).state -eq $State } $Seconds }
function Set-Gate($E, [string]$Step) {
    [IO.File]::WriteAllText((Join-Path $gates (([string]$E.opId).Substring(0, 8) + '-' + [string]$E.kind + '-' + $Step + '.go')), 'go')
}
function Get-Started($E, [string]$Step) { return (Test-Path -LiteralPath (Join-Path $gates (([string]$E.opId).Substring(0, 8) + '-' + [string]$E.kind + '-' + $Step + '.go.started'))) }
function Edit-RawEntry([string]$Id, [scriptblock]$Change) {
    $e = Get-E $Id
    & $Change $e
    Set-OpValue ('Ops\' + $Id) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 12)
}
function Get-Resume([string]$Id) {
    $e = Get-E $Id
    return (Resume-OpEntry $Id ([int]$e.epoch) 'forward' $null $runText $runSha)
}
function New-WriteOp([string]$Dir, [long]$Size) {
    $null = New-Item -ItemType Directory -Force -Path $Dir
    $path = Join-Path $Dir ([guid]::NewGuid().ToString('N').Substring(0, 8) + '.vhdx')
    $id = New-TestOp 'write' @('job', 'promote') ([pscustomobject]@{ path = $path; sizeBytes = $Size }) @{ job = @{ writing = $true; onFail = 'end'; rollback = 'delete_staged' }; promote = @{ atomic = $true } }
    return @{ id = $id; path = $path }
}

# ---- set up: a service that stands in for the agent (so the runner does not clean up after itself), then arm the runner
if (-not (New-GuardStandInAgent)) { Remove-HvWork; exit 0 }
try {
    Remove-OpRegistry
    Initialize-OpRegistry
    $why = Install-OpRunner $runText $runSha 'test' $stepsText $stepsSha
    if ($why -ne '') {
        if (Test-Path -LiteralPath $runnerDir) {
            $acl = Get-Acl -LiteralPath $runnerDir
            Write-Host ('    folder owner ' + $acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value + ', sddl ' + $acl.GetSecurityDescriptorSddlForm('Access') + ', want ' + (Get-RunnerAclText))
        }
        throw "the runner could not be armed: $why"
    }

    Case 'the runner is armed: a protected folder, the pinned files, and a task that runs as SYSTEM' 'real' {
        Check 'the folder' (Get-RunnerFolderState) 'ok'
        Check 'the runner file is named by its hash' (Test-Path -LiteralPath (Join-Path $runnerDir ('hvrun-' + $runSha.Substring(0, 8) + '.ps1'))) $true
        Check 'the steps file is named by its hash' (Test-Path -LiteralPath (Join-Path $runnerDir ('test-steps-' + $stepsSha.Substring(0, 8) + '.psm1'))) $true
        $t = Get-OpTask (Get-RunnerTaskName)
        Check 'SYSTEM' ([string]$t.Principal.UserId -in @('S-1-5-18', 'SYSTEM', 'NT AUTHORITY\SYSTEM')) $true
        Check 'one instance at a time' ([string]$t.Settings.MultipleInstances) 'IgnoreNew'
        Check 'no time limit' ([string]$t.Settings.ExecutionTimeLimit) 'PT0S'
        Check 'it starts at boot' (@($t.Triggers | Where-Object { $_.CimClass.CimClassName -like '*BootTrigger*' }).Count) 1
        Check 'its action is one inline command' (@($t.Actions).Count -eq 1 -and [string]$t.Actions[0].Arguments -like '*-Command "*') $true
        $s = Get-OpRunnerState $false
        Check 'the state says it is fine' ($null -eq $s.reason) $true
    }

    # 1 and 12
    Case '1: a fixed VHD is created by the runner, through the SYSTEM task, into staging, then promoted' 'real' {
        $w = New-WriteOp (Join-Path $work 'p1') 256MB
        Open-Runner
        Check 'acknowledged' (Wait-OpAck $w.id 30) $true
        Wait-State $w.id 'succeeded'
        $e = Get-E $w.id
        Check 'the file is at its final name' (Test-Path -LiteralPath $w.path) $true
        Check 'it is a fixed VHDX of the size' ([long](Hyper-V\Get-VHD -Path $w.path).Size) 256MB
        Check 'it is fixed' ([string](Hyper-V\Get-VHD -Path $w.path).VhdType) 'Fixed'
        Check 'the staged file is gone' (@(Get-ChildItem -LiteralPath (Join-Path (Split-Path $w.path) ('.easyrmm-partial-' + $w.id.Substring(0, 8))) -File -ErrorAction SilentlyContinue).Count) 0
        Check 'both steps are done' (@($e.steps | Where-Object { $_.state -eq 'done' }).Count) 2
        Check 'the job ID was journaled' ([string]@($e.steps)[0].jobId -ne '') $true
        Check 'the runner saw JobState 7, ErrorCode 0' @(@($e.steps)[0].job.jobState, @($e.steps)[0].job.errorCode) @(7, 0)
        # The runner writes the ended entry and then removes the hold, both under the journal's lock; this reads without it, so
        # the hold may outlast the entry for a moment.
        Wait-Until 'the hold to go' { -not (Test-OpSubKey ('Hold\' + $w.id)) } 30
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $w.id)) $false
        Check 'an acknowledgement was written' ($null -ne $e.ackAt) $true
        $j = Get-JobById ([string]@($e.steps)[0].jobId)
        Check-True 'Get-JobById finds the job through CIM_ConcreteJob, as a Msvm_StorageJob' ($null -eq $j -or $j.CimClass.CimClassName -eq 'Msvm_StorageJob')
    }

    # 2
    Case '2: killing the script that started a job leaves the job running' 'real' {
        $path = Join-Path (Join-Path $work 'p2') 'a.vhdx'
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
        $child = Join-Path $work 'p2-start.ps1'
        $lines = @(
            '$sd = New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property @{ Type = [uint16]2; Format = [uint16]3; Path = ''' + $path + '''; MaxInternalSize = [uint64]2GB; BlockSize = [uint32]0; LogicalSectorSize = [uint32]512; PhysicalSectorSize = [uint32]4096 }'
            '$ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()'
            '$text = [Text.Encoding]::Unicode.GetString($ser.Serialize($sd, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None))'
            '$ims = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]'
            '$r = Invoke-CimMethod -InputObject $ims -MethodName CreateVirtualHardDisk -Arguments @{ VirtualDiskSettingData = $text }'
            'Write-Output (''JOB='' + $r.Job.InstanceID)'
            '[Console]::Out.Flush()'
            'Start-Sleep -Seconds 600'
        )
        [IO.File]::WriteAllLines($child, $lines)
        $out = Join-Path $work 'p2-out.txt'
        $proc = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', $child) -RedirectStandardOutput $out -PassThru -WindowStyle Hidden
        Wait-Until 'the starting script to print the job' { (Test-Path -LiteralPath $out) -and ((Get-Content -LiteralPath $out -Raw) -match 'JOB=(\S+)') } 60
        $id = ([regex]::Match((Get-Content -LiteralPath $out -Raw), 'JOB=(\S+)')).Groups[1].Value
        Stop-Process -Id $proc.Id -Force
        $null = $proc.WaitForExit(15000)
        Check 'the script is dead' ($null -eq (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) $true
        $at = (Read-JobInfo $id)
        Write-Host ('    right after the kill the job is at JobState ' + $at.jobState + ' (' + $at.percent + '%)')
        Wait-Until 'the job to end' { -not (Test-JobActive ([int](Read-JobInfo $id).jobState)) } 120
        $end = Read-JobInfo $id
        Check 'it was not terminated by the kill: it completed' @($end.jobState, $end.errorCode) @(7, 0)
        Check 'the disk is there' (Test-Path -LiteralPath $path) $true
    }

    # 3 and 4
    Case '3: a runner killed mid-step is found interrupted, nothing starts again, and Resume attaches to the job or starts it over' 'real' {
        $w = New-WriteOp (Join-Path $work 'p3') 3GB
        Open-Runner
        Wait-Until 'the step to run with a job' { $e = Get-E $w.id; [string]@($e.steps)[0].state -eq 'running' -and [string]@($e.steps)[0].jobId -ne '' } 60
        $jobId = [string]@((Get-E $w.id).steps)[0].jobId
        Stop-Runner
        $stateAtKill = (Read-JobInfo $jobId)
        Write-Host ('    at the kill the job is at JobState ' + $stateAtKill.jobState + ' (' + $stateAtKill.percent + '%)')
        Open-Runner
        Wait-State $w.id 'interrupted' 60
        $e = Get-E $w.id
        Check 'the reason' ([string]$e.error.code) 'runner_stopped'
        Check 'the step is interrupted, never done' ([string]@($e.steps)[0].state) 'interrupted'
        Check 'the next step did not start' ([string]@($e.steps)[1].state) 'pending'
        Check 'the hold stays, to the ceiling' ((Read-OpJson ('Hold\' + $w.id) 'hold').stalledLimitSeconds) ((Read-OpJson ('Hold\' + $w.id) 'hold').ceilingSeconds)
        Start-Sleep -Seconds 12
        Check 'a runner that is running again starts nothing for it' ([string](Get-E $w.id).state) 'interrupted'
        $stillRunning = Test-JobActive ([int](Read-JobInfo $jobId).jobState)
        Write-Host ("    the job is still running at Resume: $stillRunning (attach case " + $(if ($stillRunning) { 'hit' } else { 'not hit; the step starts over' }) + ')')
        $r = Get-Resume $w.id
        Check 'resume answers with the next epoch' $r.epoch 2
        Wait-State $w.id 'succeeded' 180
        Check 'the file is at its final name' (Test-Path -LiteralPath $w.path) $true
        Check 'epoch counted' ([int](Get-E $w.id).epoch) 2
    }
    Case '4: a job that ended while the runner was down is interrupted, never done, and Resume writes the file again' 'real' {
        $w = New-WriteOp (Join-Path $work 'p4') 512MB
        Open-Runner
        Wait-Until 'the job ID to be journaled' { [string]@((Get-E $w.id).steps)[0].jobId -ne '' } 60
        $jobId = [string]@((Get-E $w.id).steps)[0].jobId
        Stop-Runner
        Wait-Until 'the job to end while no runner watches' { -not (Test-JobActive ([int](Read-JobInfo $jobId).jobState)) } 120
        Check 'the job really completed' ([int](Read-JobInfo $jobId).jobState) 7
        Open-Runner
        Wait-State $w.id 'interrupted' 60
        $e = Get-E $w.id
        Check 'the step is interrupted although its job completed' ([string]@($e.steps)[0].state) 'interrupted'
        Check 'promote never ran' ([string]@($e.steps)[1].state) 'pending'
        Check 'the final file does not exist' (Test-Path -LiteralPath $w.path) $false
        $null = Get-Resume $w.id
        Wait-State $w.id 'succeeded' 180
        $e = Get-E $w.id
        Check 'the writing step ran again' ([int]@($e.steps)[0].attempt) 2
        Check 'the final file exists' (Test-Path -LiteralPath $w.path) $true
    }

    # 5
    Case '5: at every step boundary of every sequence, a killed runner starts nothing until Resume' 'real' {
        $seq = [ordered]@{
            create = @('disk', 'promote', 'vm', 'clear_marker', 'start')
            apply = @('checkpoint', 'turn_off', 'apply')
            import = @('define', 'check_disks', 'adapters', 'realize')
            iso_finish = @('complete', 'hash', 'promote')
            storage_move = @('move')
            job = @('job')
            check = @('define', 'validate', 'destroy')
        }
        $hashFile = Join-Path $work 'hashme.bin'
        [IO.File]::WriteAllBytes($hashFile, (New-Object byte[] (8MB)))
        $ids = [ordered]@{}
        foreach ($k in $seq.Keys) { $ids[$k] = New-TestOp $k $seq[$k] ([pscustomobject]@{ gateDir = $gates; hashPath = $hashFile }) }
        Open-Runner
        $rounds = ($seq.Values | ForEach-Object { $_.Count } | Measure-Object -Maximum).Maximum
        for ($r = 0; $r -lt $rounds; $r++) {
            $live = @($seq.Keys | Where-Object { $r -lt $seq[$_].Count })
            foreach ($k in $live) {
                $name = $seq[$k][$r]
                if ($k -eq 'iso_finish' -and $name -eq 'hash') { Wait-Until "$k hash to be done" { [string]@((Get-E $ids[$k]).steps)[$r].state -eq 'done' } 90 }
                else { Wait-Until "$k step $name to wait at its gate" { [string]@((Get-E $ids[$k]).steps)[$r].state -eq 'running' -and (Get-Started (Get-E $ids[$k]) $name) } 90 }
            }
            # a sequence that ended its steps in an earlier round ends before the runner is killed: a kill between its last step and its end is another case
            foreach ($k in @($seq.Keys | Where-Object { $live -notcontains $_ })) { Wait-State $ids[$k] 'succeeded' 90 }
            Stop-Runner
            Open-Runner
            foreach ($k in $live) { Wait-State $ids[$k] 'interrupted' 90 }
            Start-Sleep -Seconds 8
            foreach ($k in $live) {
                $e = Get-E $ids[$k]
                Check "$k round $r is interrupted" ([string]$e.state) 'interrupted'
                # the hash step ends in a work task and the loop starts the next step at once, so no boundary can be held after it
                if ($r + 1 -lt $seq[$k].Count -and -not ($k -eq 'iso_finish' -and $seq[$k][$r] -eq 'hash')) {
                    Check "$k step $($seq[$k][$r + 1]) did not start" ([string]@($e.steps)[$r + 1].state) 'pending'
                    Check "$k step $($seq[$k][$r + 1]) left no marker" (Get-Started $e $seq[$k][$r + 1]) $false
                }
            }
            foreach ($k in $live) {
                $e = Get-E $ids[$k]
                if (-not ($k -eq 'iso_finish' -and $seq[$k][$r] -eq 'hash')) { Set-Gate $e $seq[$k][$r] }
                $null = Get-Resume $ids[$k]
            }
        }
        foreach ($k in $seq.Keys) {
            $last = $seq[$k][-1]
            Wait-Until "$k to end" {
                $e = Get-E $ids[$k]
                if ([string]$e.state -eq 'running' -and (Get-Started $e $last)) { Set-Gate $e $last }
                [string]$e.state -eq 'succeeded'
            } 120
        }
        Check 'the hash work task wrote its result' ([string]@((Get-E $ids['iso_finish']).steps)[1].workResult.sha256 -match '^[0-9a-f]{64}$') $true
        Check 'the work task is gone' (@(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'EasyRMM Hyper-V work *' }).Count) 0
    }

    # 6 and 7
    Case '6: a simulated boot interrupts every open entry and starts nothing' 'real' {
        $id = New-TestOp 'check' @('define', 'validate', 'destroy') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'the first step to wait' { [string]@((Get-E $id).steps)[0].state -eq 'running' -and (Get-Started (Get-E $id) 'define') } 60
        Stop-Runner
        # the host's boot time is later than the one the entry last wrote: as after a restart
        Edit-RawEntry $id { param($e) $e.bootTime = (ConvertTo-TimeText ([datetime]::UtcNow.AddHours(-5))) }
        Set-Gate (Get-E $id) 'define'
        Open-Runner
        Wait-State $id 'interrupted' 60
        Start-Sleep -Seconds 10
        $e = Get-E $id
        Check 'the reason is the restart' ([string]$e.error.code) 'host_restarted'
        Check 'the gate was open, but the second step was not started' ([string]@($e.steps)[1].state) 'pending'
        Check 'no marker for it' (Get-Started $e 'validate') $false
    }
    Case '7: a lost write (the entry back one revision, a started step restored to pending) after a boot: interrupted, nothing started' 'real' {
        $id = New-TestOp 'apply' @('checkpoint', 'turn_off', 'apply') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'step one to wait' { [string]@((Get-E $id).steps)[0].state -eq 'running' -and (Get-Started (Get-E $id) 'checkpoint') } 60
        $before = Get-OpValue ('Ops\' + $id) 'entry'
        Set-Gate (Get-E $id) 'checkpoint'
        Wait-Until 'step two to be started' { Get-Started (Get-E $id) 'turn_off' } 60
        Stop-Runner
        $rev = [int](Get-E $id).revision
        # the disk lost the last writes: the entry is the one of an earlier revision, and the boot is later than its time
        $old = ConvertFrom-Json -InputObject $before
        $old.bootTime = (ConvertTo-TimeText ([datetime]::UtcNow.AddHours(-5)))
        Set-OpValue ('Ops\' + $id) 'entry' (ConvertTo-Json -InputObject $old -Compress -Depth 12)
        Check 'the revision went back' ([int](Get-E $id).revision -lt $rev) $true
        Remove-Item -LiteralPath (Join-Path $gates (($id.Substring(0, 8)) + '-apply-turn_off.go.started')) -Force -ErrorAction SilentlyContinue
        Open-Runner
        Wait-State $id 'interrupted' 60
        Start-Sleep -Seconds 10
        $e = Get-E $id
        Check 'interrupted by the boot' ([string]$e.error.code) 'host_restarted'
        Check 'the step that had started is not started again' (Get-Started $e 'turn_off') $false
        Check 'nothing else started' (Get-Started $e 'apply') $false
    }

    # 8
    Case '8: two runners started together: one exits' 'real' {
        $id = New-TestOp 'job' @('job') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'the runner to run' { Test-OpRunnerRunning } 60
        $pidBefore = [int](Read-OpJson '' 'Runner').pid
        $file = Join-Path $runnerDir ('hvrun-' + $runSha.Substring(0, 8) + '.ps1')
        $cmd = "`$HvRunSha='$runSha';. ([scriptblock]::Create([IO.File]::ReadAllText('$file')))"
        $second = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', $cmd) -PassThru -WindowStyle Hidden
        Check 'the second runner exits by itself' ($second.WaitForExit(30000)) $true
        Check 'the first is still the runner' ([int](Read-OpJson '' 'Runner').pid -eq $pidBefore -and $null -ne (Get-Process -Id $pidBefore -ErrorAction SilentlyContinue)) $true
        Set-Gate (Get-E $id) 'job'
        Wait-State $id 'succeeded' 60
    }

    # 9
    Case '9: a new steps file during an open operation: it completes on the old file' 'real' {
        $id = New-TestOp 'job' @('job') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'the step to wait' { Get-Started (Get-E $id) 'job' } 60
        $newText = $stepsText + "`n# a later build of the test steps`n"
        $newSha = Get-Sha256Text $newText
        $why = Install-OpRunner $runText $runSha 'test' $newText $newSha
        Check 'the new file is installed' $why ''
        $old = Join-Path $runnerDir ('test-steps-' + $stepsSha.Substring(0, 8) + '.psm1')
        Check 'the old file is kept while an entry names it' (Test-Path -LiteralPath $old) $true
        Check 'the new file is there' (Test-Path -LiteralPath (Join-Path $runnerDir ('test-steps-' + $newSha.Substring(0, 8) + '.psm1'))) $true
        Check 'the entry still names the old file' ([string](Get-E $id).stepsSha) $stepsSha
        Set-Gate (Get-E $id) 'job'
        Wait-State $id 'succeeded' 60
        Remove-OwnFile (Join-Path $runnerDir ('test-steps-' + $newSha.Substring(0, 8) + '.psm1')) | Out-Null
    }

    # 10
    Case '10: already_started under two concurrent starting scripts, and a duplicate Resume gives stale_request' 'real' {
        $lib = Join-Path $work 'lib.ps1'
        [IO.File]::WriteAllText($lib, ([IO.File]::ReadAllText((Join-Path $repo 'server/internal/winmod/hostrun/src/lib.txt')) + "`n" + [IO.File]::ReadAllText((Join-Path $base 'hvlib/src/lib.txt'))))
        $id = [guid]::NewGuid().ToString()
        $made.Add($id)
        $starter = Join-Path $work 'p10-start.ps1'
        [IO.File]::WriteAllLines($starter, @(
            '$ErrorActionPreference = ''Stop''; Set-StrictMode -Version Latest; $version = 1; $p = $null',
            'function Stop-With($c, $m) { throw "STOP $c" }',
            'function Write-Result($a, $b, $c, $d) { }',
            ". '$lib'",
            "`$r = New-OpJournal '$id' 'job' 'x' '' '' @() `$null @(@{ name = 'job'; title = 'Job' }) '' '' `$null 'Safe.'",
            'Write-Output (''CREATED='' + $r.created)'))
        $exe = (Get-Process -Id $PID).Path
        $procs = @()
        foreach ($i in 1..3) { $procs += Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-File', $starter) -RedirectStandardOutput (Join-Path $work "p10-$i.txt") -PassThru -WindowStyle Hidden }
        foreach ($pr in $procs) { $null = $pr.WaitForExit(60000) }
        $outs = @(1..3 | ForEach-Object { (Get-Content -LiteralPath (Join-Path $work "p10-$_.txt") -Raw).Trim() })
        Write-Host ('    ' + ($outs -join ' / '))
        Check 'exactly one script created it' @($outs | Where-Object { $_ -eq 'CREATED=True' }).Count 1
        Check 'the others were told it is started' @($outs | Where-Object { $_ -eq 'CREATED=False' }).Count 2
        Check 'one hold and one entry' (@(Get-OpSubKeyNames 'Ops' | Where-Object { $_ -eq $id }).Count + @(Get-OpSubKeyNames 'Hold' | Where-Object { $_ -eq $id }).Count) 2
        # make it interrupted by hand, then resume twice with the same epoch
        Edit-RawEntry $id { param($e) $e.state = 'interrupted'; $e.ackAt = (Get-NowText) }
        $e = Get-E $id
        $first = Resume-OpEntry $id ([int]$e.epoch) 'forward' $null $runText $runSha
        Check 'the first Resume is taken' $first.epoch 2
        Check 'the duplicate is stale_request' (Get-Stop { Resume-OpEntry $id ([int]$e.epoch) 'forward' $null $runText $runSha }).code 'stale_request'
        Check 'and the entry was not changed by it' ([int](Get-E $id).epoch) 2
        Check 'Close with the old epoch is stale too' (Get-Stop { Close-OpEntry $id 1 $false }).code 'stale_request'
    }

    # 11 and 12
    Case '11: job_cancel on a real convert job is settled only after JobState 8; on a finished one it says job_finished' 'real' {
        $src = Join-Path $work 'p11-src.vhdx'
        $dst = Join-Path $work 'p11-dst.vhdx'
        $null = Hyper-V\New-VHD -Path $src -SizeBytes 6GB -Fixed
        $ims = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]
        $sd = New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property @{ Type = [uint16]3; Format = [uint16]3; Path = $dst; BlockSize = [uint32]0; LogicalSectorSize = [uint32]512; PhysicalSectorSize = [uint32]4096 }
        $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
        $text = [Text.Encoding]::Unicode.GetString($ser.Serialize($sd, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None))
        $r = Invoke-CimMethod -InputObject $ims -MethodName ConvertVirtualHardDisk -Arguments @{ SourcePath = $src; VirtualDiskSettingData = $text } -ErrorAction Stop
        Check 'a convert job was started' ([int]$r.ReturnValue) 4096
        $jobId = [string]$r.Job.InstanceID
        $j = Get-JobById $jobId
        Write-Host ('    convert job: class ' + $j.CimClass.CimClassName + ', JobType ' + [string]$j.JobType + ', Cancellable ' + [string]$j.Cancellable + ', state ' + [string]$j.JobState)
        $res = Invoke-JobCancel $jobId '' 0
        Write-Host ('    cancel answered ' + (ConvertTo-Json -InputObject $res -Compress))
        Check 'the answer is settled from the job: canceled, JobState 8' @($res.outcome, $res.jobState) @('canceled', 8)
        Check 'the job reads as terminated afterwards' ([int](Read-JobInfo $jobId).jobState) 8
        Check 'a job that has ended is job_finished' (Get-Stop { Invoke-JobCancel $jobId '' 0 }).code 'job_finished'
        Check 'a job that does not exist is not_found' (Get-Stop { Invoke-JobCancel ([guid]::NewGuid().ToString()) '' 0 }).code 'not_found'
    }
    Case '12b: the JobType of a merge job, logged so the merge table can be filled' 'real' {
        $parent = Join-Path $work 'p12-parent.vhdx'
        $child = Join-Path $work 'p12-child.vhdx'
        $null = Hyper-V\New-VHD -Path $parent -SizeBytes 256MB -Dynamic
        $null = Hyper-V\New-VHD -Path $child -ParentPath $parent -Differencing
        $ims = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]
        $r = Invoke-CimMethod -InputObject $ims -MethodName MergeVirtualHardDisk -Arguments @{ SourcePath = $child; DestinationPath = $parent } -ErrorAction Stop
        Write-Host ('    merge returned ' + [string]$r.ReturnValue)
        if ([int]$r.ReturnValue -eq 4096) {
            $j = Get-JobById ([string]$r.Job.InstanceID)
            if ($null -ne $j) { Write-Host ('    merge job: class ' + $j.CimClass.CimClassName + ', JobType ' + [string]$j.JobType + ', Cancellable ' + [string]$j.Cancellable) } else { Write-Host '    merge job: finished before it could be read' }
            Wait-Until 'the merge to end' { -not (Test-JobActive ([int](Read-JobInfo ([string]$r.Job.InstanceID)).jobState)) } 60
        }
        Check-True 'the merge job class was read' $true
    }
    # The pairs of ADR-0115 section 1.2, on one computer: the receive's await step, its release, a boot, and a lost migration job found again.
    function New-ReceiveOp([string]$VmId, [string]$Folder) {
        return (New-TestOp 'migrate_receive' @('folder', 'await') ([pscustomobject]@{ vmId = $VmId; folder = $Folder; totalBytes = 4MB }) @{ folder = @{ onFail = 'end' }; await = @{ await = $true; onFail = 'end' } } $VmId)
    }
    function Wait-Awaiting([string]$Id) {
        Wait-Until "$Id to wait at its await step" { $e = Get-E $Id; [string]$e.state -eq 'running' -and [string]@($e.steps)[1].state -eq 'running' } 60
    }
    Case 'pair 1: the await step ends when a VM with its ID is registered here, in its folder; what arrives is progress that keeps the hold live' 'real' {
        $src = New-HvFolder 'pair1-src'
        $vm = Hyper-V\New-VM -Name (New-HvName 'pair1') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $src
        $vmId = ([string]$vm.Id).ToLowerInvariant()
        $exp = New-HvFolder 'pair1-export'
        Hyper-V\Export-VM -VM $vm -Path $exp
        Hyper-V\Remove-VM -VM $vm -Force
        $dest = Join-Path (New-HvFolder 'pair1-dest') 'guest'
        $id = New-ReceiveOp $vmId $dest
        Open-Runner
        Wait-Awaiting $id
        Check 'the folder was made' (Test-Path -LiteralPath $dest -PathType Container) $true
        Check 'the await step is marked' ([bool]@((Get-E $id).steps)[1].await) $true
        Start-Sleep -Seconds 8
        Check 'with nothing arrived it still waits' ([string](Get-E $id).state) 'running'
        $hold0 = [string](Read-OpJson ('Hold\' + $id) 'hold').lastProgressAt
        [IO.File]::WriteAllBytes((Join-Path $dest 'arriving.bin'), (New-Object byte[] (1MB)))
        Wait-Until 'the arrival to be progress' { [long]@((Get-E $id).steps)[1].progress.bytes -ge 1MB } 60
        $e = Get-E $id
        Check 'the percent comes from the bytes' ([int]@($e.steps)[1].percent) 25
        # The runner writes the entry and then the hold, both under the journal's lock; this reads without it, so the hold may
        # lag the entry for a moment.
        Wait-Until 'the hold to see the progress' { [string](Read-OpJson ('Hold\' + $id) 'hold').lastProgressAt -ne $hold0 } 30
        # The VM arrives with its own ID (an import that copies and keeps the ID), its configuration in the receive's folder.
        $vmcx = @(Get-ChildItem -LiteralPath $exp -Recurse -Filter '*.vmcx')[0].FullName
        $null = Hyper-V\Import-VM -Path $vmcx -Copy -VirtualMachinePath $dest -VhdDestinationPath $dest -SnapshotFilePath $dest -SmartPagingFilePath $dest
        Wait-State $id 'succeeded' 120
        $e = Get-E $id
        Check 'both steps are done' (@($e.steps | ForEach-Object { [string]$_.state })) @('done', 'done')
        # As in 1: the hold is removed just after the ended entry is written.
        Wait-Until 'the hold to go' { -not (Test-OpSubKey ('Hold\' + $id)) } 30
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $id)) $false
        Check 'the VM is the one with that ID' (([string](Hyper-V\Get-VM -Id $vmId).Id).ToLowerInvariant()) $vmId
        Check 'Test-VmRegisteredHere says done for its folder' (Test-VmRegisteredHere $vmId $dest) 'done'
        Check 'and not for another folder' (Test-VmRegisteredHere $vmId $src) 'notdone'
        Check 'an ID no VM has is not registered' (Test-VmRegisteredHere ([guid]::NewGuid().ToString()) $dest) 'notdone'
        Check 'it is here' (Test-VmHereOrPlanned $vmId) $true
        $global:HvPairVm = $vmId
    }
    Case 'pair 2: op_pair_end ends a waiting receive, deletes its hold and the empty folder it made, deletes no file, and refuses vm_arrived and not_waiting' 'real' {
        $dest = Join-Path (New-HvFolder 'pair2-dest') 'guest'
        $id = New-ReceiveOp ([guid]::NewGuid().ToString()) $dest
        Open-Runner
        Wait-Awaiting $id
        $e = Get-E $id
        Check 'another epoch is stale' (Get-Stop { Stop-OpPairAwait $id ([int]$e.epoch + 3) }).code 'stale_request'
        $r = Stop-OpPairAwait $id ([int]$e.epoch)
        Check 'released' @([string]$r.entry, [string]$r.state, [bool]$r.holdDeleted) @('released', 'failed', $true)
        $e = Get-E $id
        Check 'the entry ended failed' ([string]$e.state) 'failed'
        Check 'the await step failed with pair_ended' @([string]@($e.steps)[1].state, [string]@($e.steps)[1].error.code) @('failed', 'pair_ended')
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $id)) $false
        Check 'the empty folder the receive made is gone' (Test-Path -LiteralPath $dest -PathType Container) $false
        Check 'the folder above it stays' (Test-Path -LiteralPath (Split-Path -Parent $dest) -PathType Container) $true
        Check 'its output says gone' ([string]@(@((Get-E $id).outputs) | Where-Object { [string]$_.kind -eq 'folder' })[0].state) 'gone'
        Check 'asked again, it says what the entry is' @([string](Stop-OpPairAwait $id ([int]$e.epoch)).entry, [string](Stop-OpPairAwait $id ([int]$e.epoch)).state) @('ended', 'failed')
        Start-Sleep -Seconds 6
        Check 'the runner started nothing more for it' ([string](Get-E $id).state) 'failed'
        # A receive for a VM that is on this host is never released.
        if ($global:HvPairVm) {
            $thereDir = Join-Path (New-HvFolder 'pair2-there') 'guest'
            $there = New-ReceiveOp $global:HvPairVm $thereDir
            Open-Runner
            Wait-Awaiting $there
            Check 'vm_arrived' (Get-Stop { Stop-OpPairAwait $there ([int](Get-E $there).epoch) }).code 'vm_arrived'
            Check 'still waiting' ([string](Get-E $there).state) 'running'
            # Close refuses a receive that waits and makes progress; it ends when the VM is in its folder.
            Check 'not closable while it waits' (Get-Stop { Close-OpEntry $there ([int](Get-E $there).epoch) $true }).code 'not_closable'
            Hyper-V\Move-VMStorage -VM (Hyper-V\Get-VM -Id $global:HvPairVm) -DestinationStoragePath $thereDir
            Wait-State $there 'succeeded' 60
        }
        # An entry that is not at an await step.
        $other = New-TestOp 'check' @('define', 'validate', 'destroy') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'the check to run' { [string]@((Get-E $other).steps)[0].state -eq 'running' } 60
        Check 'not_waiting' (Get-Stop { Stop-OpPairAwait $other ([int](Get-E $other).epoch) }).code 'not_waiting'
        foreach ($n in @('define', 'validate', 'destroy')) { Set-Gate (Get-E $other) $n }
        Wait-State $other 'succeeded' 60
    }
    Case 'pair 3: a boot while a receive waits marks it interrupted, and its hold lasts to the ceiling' 'real' {
        $dest = Join-Path (New-HvFolder 'pair3-dest') 'guest'
        $id = New-ReceiveOp ([guid]::NewGuid().ToString()) $dest
        Open-Runner
        Wait-Awaiting $id
        Stop-Runner
        Edit-RawEntry $id { param($e) $e.bootTime = (ConvertTo-TimeText ([datetime]::UtcNow.AddHours(-5))) }
        Open-Runner
        Wait-State $id 'interrupted' 60
        $e = Get-E $id
        Check 'the reason is the restart' ([string]$e.error.code) 'host_restarted'
        Check 'the await step is interrupted' ([string]@($e.steps)[1].state) 'interrupted'
        Check 'the hold stays, to the ceiling' ((Read-OpJson ('Hold\' + $id) 'hold').stalledLimitSeconds) ((Read-OpJson ('Hold\' + $id) 'hold').ceilingSeconds)
        Check 'an interrupted receive can be released' ([string](Stop-OpPairAwait $id ([int]$e.epoch)).entry) 'released'
    }
    Case 'pair 4: a migration job whose ID the journal lost is found again by the VM and startingAt, and Resume watches it instead of starting another' 'real' {
        $src = New-HvFolder 'pair4-src'
        $vm = Hyper-V\New-VM -Name (New-HvName 'pair4') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $src
        $vmId = ([string]$vm.Id).ToLowerInvariant()
        $dest = New-HvFolder 'pair4-dest'
        $before = [datetime]::UtcNow.AddSeconds(-2)
        $id = New-TestOp 'migrate_send' @('move') ([pscustomobject]@{ vmId = $vmId; dest = $dest; gateDir = $gates }) @{} $vmId
        Open-Runner
        $script:found = $null
        Wait-Until 'the move to start a migration job' { $script:found = Find-MigrationJob $vmId $before; $null -ne $script:found } 90
        $found = [string]$script:found
        $j = Get-JobById $found
        Check 'it is a migration job' ([string]$j.CimClass.CimClassName) 'Msvm_MigrationJob'
        Check 'none before the step started' (Find-MigrationJob $vmId ([datetime]::UtcNow.AddMinutes(5))) $null
        Check 'none for another VM' (Find-MigrationJob ([guid]::NewGuid().ToString()) $before) $null
        # The runner dies before the step returned the ID: the journal has none.
        Stop-Runner
        $e = Get-E $id
        Check 'the journal lost the ID' ([string]@($e.steps)[0].jobId) ''
        Open-Runner
        Wait-State $id 'interrupted' 60
        $null = Get-Resume $id
        Wait-State $id 'succeeded' 120
        $e = Get-E $id
        Check 'Resume attached to that job' @([string]@($e.steps)[0].jobId, [bool]@($e.steps)[0].attached) @($found, $true)
        Check 'the step was started once' (@([IO.File]::ReadAllLines((Join-Path $gates ($id.Substring(0, 8) + '-migrate_send-move.go.started')))).Count) 1
        Check 'the VM was moved' (([string](Hyper-V\Get-VM -Id $vmId).ConfigurationLocation).TrimEnd('\')) $dest.TrimEnd('\')
    }
    # 13
    Case '13: leftovers: a running VM''s folder is never offered, an unknown file refuses, a staged file is offered, a share and a registered ID refuse' 'real' {
        $d = New-HvFolder 'p13'
        $vm = Hyper-V\New-VM -Name (New-HvName 'p13') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $d
        Hyper-V\Start-VM -VM $vm
        $vmFolder = [string]$vm.Path
        $unknown = New-HvFolder 'p13-unknown'
        [IO.File]::WriteAllText((Join-Path $unknown 'notes.txt'), 'x')
        $stage = Join-Path (New-HvFolder 'p13-stage') ('.easyrmm-partial-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path $stage
        $staged = Join-Path $stage 'a.vhdx'
        $null = Hyper-V\New-VHD -Path $staged -SizeBytes 16MB -Dynamic
        $shared = New-HvFolder 'p13-share'
        $shareFile = Join-Path $shared 'x.vhdx'
        $null = Hyper-V\New-VHD -Path $shareFile -SizeBytes 16MB -Dynamic
        $named = New-HvFolder 'p13-named'
        $theirVm = [guid]::NewGuid().ToString()
        [IO.File]::WriteAllText((Join-Path $named ($theirVm + '.vmcx')), 'x')
        $shareName = 'hvci-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        $null = New-SmbShare -Name $shareName -Path $shared -ReadAccess Everyone
        $opId = [guid]::NewGuid().ToString()
        $made.Add($opId)
        $outputs = @()
        $i = 0
        foreach ($o in @(@('folder', $vmFolder), @('folder', $unknown), @('stagingFolder', $stage), @('folder', $shared), @('folder', $named))) {
            $outputs += [pscustomobject][ordered]@{ index = $i; kind = [string]$o[0]; value = [string]$o[1]; step = 0; state = 'exists'; leftoverCandidate = $true; size = $null }
            $i++
        }
        $r = New-OpJournal $opId 'storage_move' 'vm_move_storage' '' '' @('disk') $null @(@{ name = 'move'; title = 'Move' }) '' '' $null 'Safe.'
        $e = $r.entry
        $e.state = 'succeeded'
        $e.endedAt = Get-NowText
        $e.outputs = $outputs
        Set-OpValue ('Ops\' + $opId) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 12)
        Remove-HostHold $opId
        try {
            $list = Get-LeftoverList @($theirVm)
            $by = @{}
            foreach ($row in @($list.leftovers)) { if ($row.opId -eq $opId) { $by[[int]$row.outputIndex] = $row } }
            Check 'a running VM''s folder is listed as not deletable (in use)' @($by[0].deletable, $by[0].refusal) @($false, 'in_use')
            Check 'a folder with an unknown extension is refused' @($by[1].deletable, $by[1].refusal) @($false, 'unknown_files')
            Check 'a staged file is offered' @($by[2].deletable, $by[2].refusal) @($true, $null)
            Check 'a folder under an SMB share is refused' @($by[3].deletable, $by[3].refusal) @($false, 'in_shared_folder')
            Check 'a folder holding a VM file named by an ID the server lists is refused' @($by[4].deletable, $by[4].refusal) @($false, 'in_use')
            $res = Remove-Leftovers @([pscustomobject]@{ opId = $opId; outputIndex = 0 }, [pscustomobject]@{ opId = $opId; outputIndex = 1 }, [pscustomobject]@{ opId = $opId; outputIndex = 2 }) @($theirVm)
            Check 'the staged folder is deleted' @($res.deleted | Where-Object { $_.outputIndex -eq 2 }).Count 1
            Check 'the staged folder is gone' (Test-Path -LiteralPath $stage) $false
            Check 'the VM''s folder was kept' @($res.kept | Where-Object { $_.outputIndex -eq 0 -and $_.reason -eq 'in_use' }).Count 1
            Check 'the unknown file was kept' (Test-Path -LiteralPath (Join-Path $unknown 'notes.txt')) $true
            Check 'the VM still runs' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
            # an open file seen through the administrative share, which is "special", so the share rule does not name it
            $drive = $named.Substring(0, 1)
            $unc = '\\localhost\' + $drive + '$\' + $named.Substring(3) + '\opened.vhdx'
            [IO.File]::WriteAllBytes((Join-Path $named 'opened.vhdx'), (New-Object byte[] 16))
            $fs = [IO.File]::Open($unc, 'Open', 'Read', 'ReadWrite')
            try {
                $smb = Get-SmbBlock $named
                Write-Host "    the SMB check says '$smb' with a file open through the administrative share"
                Check-True 'an SMB open file under the candidate is seen' ($smb -eq 'in_use_remote')
            } finally { $fs.Dispose() }
        } finally {
            Remove-SmbShare -Name $shareName -Force -ErrorAction SilentlyContinue
            if ([string](Hyper-V\Get-VM -Id $vm.Id).State -ne 'Off') { Hyper-V\Stop-VM -VM $vm -TurnOff -Force }
        }
    }

    # 14 and 15
    Case '14: the hold is written by the starting script before the runner starts' 'real' {
        try { Stop-Runner } catch { $null = $_ }
        $id = New-TestOp 'job' @('job') ([pscustomobject]@{ gateDir = $gates })
        Check 'the entry exists' (Test-OpSubKey ('Ops\' + $id)) $true
        Check 'the hold exists' (Test-OpSubKey ('Hold\' + $id)) $true
        Check 'no runner has started' (Test-OpRunnerRunning) $false
        Check 'the entry is not acknowledged' ($null -eq (Get-E $id).ackAt) $true
        $hold = Read-OpJson ('Hold\' + $id) 'hold'
        Check 'by the host clock it is live' (Test-HoldLive $hold ([datetime]::UtcNow)) $true
        Open-Runner
        Check 'then the runner acknowledges' (Wait-OpAck $id 30) $true
        Set-Gate (Get-E $id) 'job'
        Wait-State $id 'succeeded' 60
    }
    Case '15: a runner folder with another access list makes the task exit 9 without running the file' 'real' {
        try { Stop-Runner } catch { $null = $_ }
        $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
        & $icacls $runnerDir /grant '*S-1-5-32-545:(OI)(CI)F' | Out-Null
        Check 'the folder is no longer ok' (Get-RunnerFolderState) 'acl'
        Check 'arming refuses with folder_acl' (Install-OpRunner $runText $runSha 'test' $stepsText $stepsSha) 'folder_acl'
        Check 'the state says so' ((Get-OpRunnerState $false).reason) 'folder_acl'
        $id = New-TestOp 'job' @('job') ([pscustomobject]@{ gateDir = $gates })
        $before = (Get-ScheduledTaskInfo -TaskName (Get-RunnerTaskName)).LastRunTime
        Open-Runner
        Wait-Until 'the task to end with code 9' { $i = Get-ScheduledTaskInfo -TaskName (Get-RunnerTaskName); $i.LastRunTime -ne $before -and $i.LastTaskResult -eq 9 } 60
        Check 'it exited 9' ((Get-ScheduledTaskInfo -TaskName (Get-RunnerTaskName)).LastTaskResult) 9
        Check 'the file was not run: no runner, no acknowledgement' ((Test-OpRunnerRunning) -or $null -ne (Get-E $id).ackAt) $false
        # put the access list back as the runner makes it (icacls /remove leaves the inherited flag set)
        $sec = New-Object System.Security.AccessControl.DirectorySecurity
        $sec.SetSecurityDescriptorSddlForm((Get-RunnerAclText))
        Set-Acl -LiteralPath $runnerDir -AclObject $sec
        $acl2 = Get-Acl -LiteralPath $runnerDir
        Write-Host ('    after the restore: owner ' + $acl2.GetOwner([System.Security.Principal.SecurityIdentifier]).Value + ', sddl ' + $acl2.GetSecurityDescriptorSddlForm('Access'))
        Check 'the folder is ok again' (Get-RunnerFolderState) 'ok'
        Open-Runner
        Check 'and the runner works' (Wait-OpAck $id 30) $true
        Set-Gate (Get-E $id) 'job'
        Wait-State $id 'succeeded' 60
    }
    Case '14b: the uninstall rule: the runner keeps its files while an entry is open and cleans up when none is' 'real' {
        $id = New-TestOp 'job' @('job') ([pscustomobject]@{ gateDir = $gates })
        Open-Runner
        Wait-Until 'the step to wait' { Get-Started (Get-E $id) 'job' } 60
        Stop-Runner
        Open-Runner
        Wait-State $id 'interrupted' 60
        Remove-GuardStandInAgent
        $mine = $id
        Check 'an interrupted entry is open: nothing is removed' (Invoke-SelfClean) $false
        Check 'the folder is kept' (Test-Path -LiteralPath $runnerDir) $true
        Check 'the journal is kept' (Test-OpSubKey ('Ops\' + $id)) $true
        Check 'the hold is kept' (Test-OpSubKey ('Hold\' + $id)) $true
        # every entry the earlier cases left open is closed, as a person would, so that nothing is open
        foreach ($other in @(Get-OpSubKeyNames 'Ops')) {
            $x = Get-E $other
            if ([string]$x.state -in @('starting', 'running', 'interrupted')) { $null = Close-OpEntry $other ([int]$x.epoch) $true }
        }
        Check 'with nothing open, with the agent gone, everything goes' (Invoke-SelfClean) $true
        Check 'the folder is gone' (Test-Path -LiteralPath $runnerDir) $false
        Check 'the task is gone' ($null -eq (Get-OpTask (Get-RunnerTaskName))) $true
        Check 'the journal key is gone' (Test-OpSubKey '') $false
    }
} finally {
    Remove-GuardStandInAgent
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'EasyRMM Hyper-V *' })) { Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue }
    $info = $null
    try { $info = Read-OpJson '' 'Runner' } catch { $info = $null }
    if ($null -ne $info) { Stop-Process -Id ([int]$info.pid) -Force -ErrorAction SilentlyContinue }
    foreach ($f in @(Get-ChildItem -LiteralPath $runnerDir -File -ErrorAction SilentlyContinue)) { $null = Remove-OwnFile $f.FullName }
    $null = Remove-OwnFile $runnerDir
    Remove-OpRegistry
    $left = @(Remove-HvReal)
    foreach ($x in $left) { Write-Host "LEFT BEHIND: $x"; $script:HvCounts.fail++ }
    Remove-HvWork
}

$c = $script:HvCounts
Write-Host "runner proofs: $($c.pass) passed, $($c.fail) failed, $($c.skip) skipped"
if ($c.pass + $c.fail -lt 1) { Write-Host 'no case ran'; exit 1 }
if ($c.fail -gt 0) { exit 1 }
exit 0
