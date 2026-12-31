# Cases for the Hyper-V failure-safety helpers (ADR-0099 section 1b; docs/notes/hyperv-safety-contract.md): the paths a write in progress
# is kept to, the host hold's clock rules, the journal and its mutex, the job reader, and the only functions that delete a file.
# Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds. The runner itself is proven by
# scripts/ci/test-hyperv-runner.ps1.

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'ops'

function New-OpsTestId { return [guid]::NewGuid().ToString() }
function Remove-OpsTestKeys([string]$Id) {
    Remove-OpSubKey ('Ops\' + $Id)
    Remove-OpSubKey ('Hold\' + $Id)
    Remove-OpSubKey ('Tombstones\' + $Id)
}

# --- paths
Case 'a path with a staging folder is refused, unless the caller is the one that cleans it' 'pure' {
    $d = New-HvFolder 'ops-path'
    $staged = Join-Path $d '.easyrmm-partial-3f2a9c1e\a.vhdx'
    Check-True 'refused' ((Get-PathReason $staged) -like '*still being written*')
    Check-True 'refused in any case' ((Get-PathReason (Join-Path $d '.EASYRMM-PARTIAL-x\a.vhdx')) -ne '')
    Check 'allowed for the cleaner' (Get-PathReason $staged $true) ''
    Check 'a name that only looks like it' (Get-PathReason (Join-Path $d 'old-partial\a.vhdx')) ''
    Check 'Assert-HostPath says path_refused' (Get-Stop { Assert-HostPath $staged }).code 'path_refused'
}
Case 'a junction or mount point is refused before anything is read about the volume (a cluster volume is one)' 'pure' {
    $d = New-HvFolder 'ops-junction'
    $target = Join-Path $d 'real'
    $null = New-Item -ItemType Directory -Path $target
    $link = Join-Path $d 'link'
    cmd.exe /c mklink /J "`"$link`"" "`"$target`"" | Out-Null
    $f = Join-Path $link 'a.vhdx'
    [IO.File]::WriteAllBytes((Join-Path $target 'a.vhdx'), (New-Object byte[] 16))
    Check-True 'the walk sees the link' (Test-ReparseUnder $f)
    Check-True 'a folder with no link is not one' (-not (Test-ReparseUnder $target))
    $v = Get-FileVerdict $f @()
    Check 'the verdict is csv_delete_refused' $v.reason 'csv_delete_refused'
    Check 'nothing was deleted' (Test-Path -LiteralPath (Join-Path $target 'a.vhdx')) $true
    Check 'Remove-FileSafely refuses too' (Remove-FileSafely $f @()).ok $false
    Check 'a folder is not removed through the link' (Remove-FolderIfEmpty $link) $false
}
Case 'a file of any other kind is refused, and so is a name that is a GUID when the server sent no list of VMs' 'pure' {
    $d = New-HvFolder 'ops-ext'
    $txt = Join-Path $d 'a.txt'
    [IO.File]::WriteAllText($txt, 'x')
    Check 'a text file' (Get-FileVerdict $txt @()).reason 'unknown_files'
    $dll = Join-Path $d 'a.dll'
    [IO.File]::WriteAllText($dll, 'x')
    Check 'a program' (Remove-FileSafely $dll @()).reason 'unknown_files'
    Check 'it is still there' (Test-Path -LiteralPath $dll) $true
}
Case 'a VM file is refused when the server sent no list of VMs, and when its name is no GUID' 'real' {
    $d = New-HvFolder 'ops-guid'
    $vmcx = Join-Path $d ((New-OpsTestId) + '.vmcx')
    [IO.File]::WriteAllText($vmcx, 'x')
    Check 'a VM file with no list' (Get-FileVerdict $vmcx $null).reason 'unknown_files'
    Check 'a name that is no GUID' (Get-FileVerdict (Join-Path $d 'config.vmcx') @()).reason 'unknown_files'
}

Case 'op_status names as missing an asked ID that has no entry and no tombstone, and no other' 'real' {
    $none = New-OpsTestId; $entry = New-OpsTestId; $tomb = New-OpsTestId
    Initialize-OpRegistry
    try {
        # An entry that cannot be read is still there.
        New-OpSubKey ('Ops\' + $entry)
        New-OpSubKey ('Tombstones\' + $tomb)
        $r = Get-OpStatus @($none, $entry, $tomb.ToUpperInvariant())
        Check 'only the one that is not there' @($r.missing) @($none)
        Check 'nothing asked, nothing missing' @((Get-OpStatus @()).missing).Count 0
    } finally { Remove-OpsTestKeys $entry; Remove-OpsTestKeys $tomb }
}

Case 'op_status never cuts an ended entry asked for by name' 'real' {
    Initialize-OpRegistry
    $ids = @(1..40 | ForEach-Object { New-OpsTestId })
    $pad = 'x' * 2000
    try {
        $i = 0
        foreach ($id in $ids) {
            $i++
            $e = [ordered]@{ opId = $id; state = 'succeeded'; endedAt = [datetime]::UtcNow.AddMinutes(-$i).ToString('o'); pad = $pad; steps = @() }
            New-OpSubKey ('Ops\' + $id)
            Set-OpValue ('Ops\' + $id) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 6)
        }
        # The oldest ended entry is the first one a cut leaves out.
        $oldest = $ids[-1]
        $r = Get-OpStatus @($oldest)
        Check 'the answer was cut' ($r.truncated.entries -gt 0) $true
        Check 'the asked entry is in it' @($r.entries | Where-Object { [string]$_.opId -eq $oldest }).Count 1
        Check 'and is not missing' @($r.missing).Count 0
    } finally { foreach ($id in $ids) { Remove-OpsTestKeys $id } }
}

# --- the hold's clock rules (contract 3.3)
Case 'a hold is live while under its ceiling and not stalled, by the host clock; a hold that cannot be read is live' 'pure' {
    $now = [datetime]::UtcNow
    function New-H([int]$StartedAgo, [int]$ProgressAgo, [int]$Stalled = 28800, [int]$Ceiling = 604800) {
        return [pscustomobject]@{ startedAt = (ConvertTo-TimeText $now.AddSeconds(-$StartedAgo)); lastProgressAt = (ConvertTo-TimeText $now.AddSeconds(-$ProgressAgo)); stalledLimitSeconds = $Stalled; ceilingSeconds = $Ceiling }
    }
    Check 'new' (Test-HoldLive (New-H 0 0) $now) $true
    Check 'progress an hour ago' (Test-HoldLive (New-H 7200 3600) $now) $true
    Check 'stalled for more than the limit' (Test-HoldLive (New-H 40000 30000) $now) $false
    Check 'over the ceiling although progressing' (Test-HoldLive (New-H 700000 5) $now) $false
    Check 'an interrupted entry holds to the ceiling (stalled limit = ceiling)' (Test-HoldLive (New-H 100000 100000 604800 604800) $now) $true
    Check 'a clock that went back' (Test-HoldLive (New-H -5000 -5000) $now) $true
    Check 'an empty hold' (Test-HoldLive ([pscustomobject]@{}) $now) $true
    Check 'a hold with a date that is no date' (Test-HoldLive ([pscustomobject]@{ startedAt = 'yesterday'; lastProgressAt = 'now'; stalledLimitSeconds = 1; ceilingSeconds = 1 }) $now) $true
}

# --- the journal (registry, mutex)
Case 'the journal: the hold is written before the entry, a second start of the same operation changes nothing, and a write flushes a new revision' 'real' {
    $id = New-OpsTestId
    try {
        $steps = @(
            @{ name = 'one'; title = 'One'; writing = $true; onFail = 'end'; rollback = 'undo_one' }
            @{ name = 'two'; title = 'Two'; atomic = $true }
        )
        $r = New-OpJournal $id 'write' 'vhd_copy' '' 'vm-a' @('disk') ([pscustomobject]@{ path = 'D:\x.vhdx' }) $steps ('a' * 64) ('b' * 64) ([pscustomobject]@{ stalledLimitSeconds = 3600; ceilingSeconds = 7200 }) 'Nothing yet.'
        Check 'created' $r.created $true
        $e = $r.entry
        Check 'state' $e.state 'starting'
        Check 'epoch' $e.epoch 1
        Check 'revision' $e.revision 1
        Check 'no acknowledgement yet' $e.ackAt $null
        Check 'journal version' $e.journalVersion 1
        Check 'two steps' @($e.steps).Count 2
        Check 'step defaults' @($e.steps)[0].onFail 'end'
        Check 'step rollback' @($e.steps)[0].rollback 'undo_one'
        Check 'the default of onFail is interrupt' @($e.steps)[1].onFail 'interrupt'
        Check 'a boot time is recorded' ($null -ne $e.bootTime) $true
        $hold = Read-OpJson ('Hold\' + $id) 'hold'
        Check 'the hold has the limits the server gave' @($hold.stalledLimitSeconds, $hold.ceilingSeconds) @(3600, 7200)
        Check 'the hold names the operation kind' $hold.kind 'write'
        Check 'the hold is live' (Test-HostHold) $true
        Check 'Get-HostHolds finds it with its entry' @(Get-HostHolds | Where-Object { $_.opId -eq $id -and $_.hasEntry -and $_.live }).Count 1
        $again = New-OpJournal $id 'write' 'vhd_copy' '' 'vm-a' @('disk') $null $steps ('a' * 64) ('b' * 64) $null 'x'
        Check 'the second start changes nothing' $again.created $false
        Check 'and it reports the entry' $again.entry.revision 1
        $progress = Set-OpStep $e 0 @{ state = 'starting'; startingAt = (Get-NowText) }
        Check 'a change of state is progress' $progress $true
        $e = Save-OpEntry $e $progress
        $back = Read-OpEntry $id
        Check 'revision 2 was written' $back.revision 2
        Check 'the step state was written' @($back.steps)[0].state 'starting'
        $null = Set-OpStep $back 0 @{ percent = 76 }
        $null = Set-OpStep $back 0 @{ percent = 40 }
        Check 'a step percentage never goes back while it runs' @($back.steps)[0].percent 76
        $null = Set-OpStep $back 0 @{ state = 'starting'; percent = 0 }
        Check 'a change of state may reset it' @($back.steps)[0].percent 0
        $idx = Add-OpOutput $back 'stagedFile' 'D:\.easyrmm-partial-3f2a9c1e\x.vhdx' 0 $true 100
        Check 'the output is a leftover candidate, planned, and named by its step' @($back.outputs)[$idx].state 'planned'
        Check 'the step names its output' @(@($back.steps)[0].outputs)[0] 0
        Check 'the output is a candidate' @($back.outputs)[$idx].leftoverCandidate $true
    } finally { Remove-OpsTestKeys $id }
    Check 'cleaned up' (Test-OpSubKey ('Ops\' + $id)) $false
}
Case 'the journal mutex is held by one at a time, and a lapsed hold is not live' 'real' {
    $mx = Lock-OpJournal
    $second = $null
    try {
        # a mutex is owned by a thread, and the same thread takes it again through another handle: ask from another process
        $probe = Join-Path $script:HvWork 'mutex-probe.ps1'
        [IO.File]::WriteAllText($probe, '$m = New-Object System.Threading.Mutex($false, ''Global\EasyRMM-HyperV-Journal''); $got = $m.WaitOne(0); if ($got) { $m.ReleaseMutex() }; Write-Output ("GOT=" + $got)')
        $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $probe 2>&1 | Out-String
        Check 'another process cannot take it at once' $out.Trim() 'GOT=False'
        $second = $null
    } finally {
        Unlock-OpJournal $mx
        if ($null -ne $second) { $second.Dispose() }
    }
    $third = New-NamedMutex 'Global\EasyRMM-HyperV-Journal'
    Check 'it can be taken after the release' $third.WaitOne(0) $true
    $third.ReleaseMutex()
    $third.Dispose()
    $id = New-OpsTestId
    try {
        Initialize-OpRegistry
        $old = [pscustomobject][ordered]@{ startedAt = (ConvertTo-TimeText ([datetime]::UtcNow.AddDays(-2))); lastProgressAt = (ConvertTo-TimeText ([datetime]::UtcNow.AddDays(-1))); stalledLimitSeconds = 28800; ceilingSeconds = 604800; kind = 'apply'; vm = '' }
        Write-HostHold $id $old
        Check 'a stalled hold is not live' @(Get-HostHolds | Where-Object { $_.opId -eq $id -and $_.live }).Count 0
        Check 'it has no entry' @(Get-HostHolds | Where-Object { $_.opId -eq $id -and -not $_.hasEntry }).Count 1
    } finally { Remove-OpsTestKeys $id }
}

# --- the start body every operation action shares (the runner start is replaced: no task is armed here)
Case 'Start-HvOperation writes the hold and the entry before the runner is started, starts it once, and the same opId only reports the entry' 'real' {
    $id = New-OpsTestId
    $origStart = (Get-Item -Path Function:\Start-OpWithRunner).ScriptBlock
    $global:HvStarts = @()
    $global:HvStartWhy = ''
    function global:Start-OpWithRunner([string]$OpId, [string]$RunText, [string]$RunSha, [string]$StepsPrefix, [string]$StepsText, [string]$StepsSha) {
        # what a started runner would see: the entry and the hold are already there
        $global:HvSeenAtStart = @{ entry = ($null -ne (Read-OpEntry $OpId)); hold = (Test-OpSubKey ('Hold\' + $OpId)) }
        $global:HvStarts += $OpId
        return $global:HvStartWhy
    }
    $keepP = $global:p
    try {
        $steps = @(@{ name = 'job'; title = 'Job'; onFail = 'end' })
        $vm = [pscustomobject]@{ Id = [guid]'AABBCCDD-0000-0000-0000-000000000001'; Name = 'vm-a' }
        $global:p = [pscustomobject]@{ opId = $id.ToUpperInvariant(); _hold = [pscustomobject]@{ stalledLimitSeconds = 3600; ceilingSeconds = 7200 } }
        $r = Start-HvOperation 'write' 'vhd_copy' (Get-Text $p 'opId') (Get-Prop $p '_hold') $vm @('disk') $null $steps 'Nothing has been written yet.' 'run' ('a' * 64) 'pkg' '' ''
        Check 'the result names the operation, in lower case' $r.opId $id
        Check 'no job yet: the runner starts it' $r.jobId $null
        Check 'the entry waits for the runner' $r.state 'starting'
        Check 'epoch' $r.epoch 1
        Check 'revision' $r.revision 1
        Check 'not started before' $r.alreadyStarted $false
        Check 'the runner was started once' @($global:HvStarts).Count 1
        Check 'the entry existed when the runner was started' $global:HvSeenAtStart.entry $true
        Check 'the hold existed when the runner was started' $global:HvSeenAtStart.hold $true
        $e = Read-OpEntry $id
        Check 'the entry names the VM, the kind and the action' @($e.vmId, $e.vmName, $e.kind, $e.action) @('aabbccdd-0000-0000-0000-000000000001', 'vm-a', 'write', 'vhd_copy')
        Check 'the safe state is the text given' $e.safeState.text 'Nothing has been written yet.'
        $hold = Read-OpJson ('Hold\' + $id) 'hold'
        Check 'the hold has the server''s limits' @($hold.stalledLimitSeconds, $hold.ceilingSeconds) @(3600, 7200)
        $again = Start-HvOperation 'write' 'vhd_copy' (Get-Text $p 'opId') (Get-Prop $p '_hold') $vm @('disk') $null $steps 'Nothing has been written yet.' 'run' ('a' * 64) 'pkg' '' ''
        Check 'the same opId reports the entry' $again.alreadyStarted $true
        Check 'with the same revision' $again.revision 1
        Check 'and starts nothing a second time' @($global:HvStarts).Count 1

        # a runner that cannot be started: nothing was started (the runner removes its own entry; the stand-in does not)
        $id2 = New-OpsTestId
        try {
            $global:HvStartWhy = 'no_ack'
            $global:p = [pscustomobject]@{ opId = $id2 }
            $s = Get-Stop { Start-HvOperation 'job' 'job_x' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @() $null $steps 'Nothing.' 'run' ('a' * 64) 'pkg' '' '' }
            Check 'the runner could not be started' $s.code 'runner_unavailable'
            Check-True 'the reason is in the sentence' ($s.message -like '*no_ack*')
            Check 'a request with no VM and no _hold still got an entry' (Read-OpEntry $id2).vmId $null
        } finally { Remove-OpsTestKeys $id2 }

        $global:p = [pscustomobject]@{}
        Check 'a request without opId is refused' (Get-Stop { Start-HvOperation 'job' 'job_x' (Get-Text $p 'opId') (Get-Prop $p '_hold') $null @() $null $steps 'Nothing.' 'run' ('a' * 64) 'pkg' '' '' }).code 'invalid_params'
    } finally {
        $global:p = $keepP
        Set-Item -Path Function:\global:Start-OpWithRunner -Value $origStart
        Remove-OpsTestKeys $id
    }
}

# --- jobs
Case 'Get-JobById finds a Msvm_StorageJob, in any case, and Get-JobRows lists it' 'real' {
    $d = New-HvFolder 'ops-job'
    $path = Join-Path $d 'job.vhdx'
    $ims = @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ImageManagementService)[0]
    $sd = New-CimInstance -ClientOnly -Namespace root\virtualization\v2 -ClassName Msvm_VirtualHardDiskSettingData -Property @{ Type = [uint16]3; Format = [uint16]3; Path = $path; MaxInternalSize = [uint64]64MB; BlockSize = [uint32]0; LogicalSectorSize = [uint32]512; PhysicalSectorSize = [uint32]4096 }
    $ser = [Microsoft.Management.Infrastructure.Serialization.CimSerializer]::Create()
    $text = [System.Text.Encoding]::Unicode.GetString($ser.Serialize($sd, [Microsoft.Management.Infrastructure.Serialization.InstanceSerializationOptions]::None))
    $r = Invoke-CimMethod -InputObject $ims -MethodName CreateVirtualHardDisk -Arguments @{ VirtualDiskSettingData = $text } -ErrorAction Stop
    Check 'a job was started' ([int]$r.ReturnValue) 4096
    $id = [string]$r.Job.InstanceID
    $j = Get-JobById $id.ToLowerInvariant()
    Check-True 'found by its ID, in lower case' ($null -ne $j)
    Write-Host ('    job class ' + $j.CimClass.CimClassName + ', JobType ' + [string]$j.JobType + ', InstanceID ' + $id)
    Check 'its class is Msvm_StorageJob' $j.CimClass.CimClassName 'Msvm_StorageJob'
    $info = Read-JobInfo $id
    Check 'Read-JobInfo says found' $info.found $true
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while ((Test-JobActive ([int](Read-JobInfo $id).jobState)) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
    $end = Read-JobInfo $id
    Check 'it completed' @($end.jobState, $end.errorCode) @(7, 0)
    Check-True 'Get-JobRows lists it with the case kept' (@(Get-JobRows | Where-Object { $_.instanceId -eq $id }).Count -eq 1)
    Check 'a job that does not exist' (Get-JobById ([guid]::NewGuid().ToString())) $null
    Check 'an empty ID' (Get-JobById '') $null
}

# --- files used by VMs
Case 'Remove-FileSafely keeps the disk a VM uses and a disk that is a parent, deletes one nobody uses, and re-reads the use at the moment' 'real' {
    $d = New-HvFolder 'ops-use'
    $vm = Hyper-V\New-VM -Name (New-HvName 'ops-use') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $d
    $disk = Join-Path $d 'used.vhdx'
    $null = Hyper-V\New-VHD -Path $disk -SizeBytes 32MB -Dynamic
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
    $child = Join-Path $d 'child.vhdx'
    $parent = Join-Path $d 'parent.vhdx'
    $null = Hyper-V\New-VHD -Path $parent -SizeBytes 32MB -Dynamic
    $null = Hyper-V\New-VHD -Path $child -ParentPath $parent -Differencing
    $free = Join-Path $d 'free.vhdx'
    $null = Hyper-V\New-VHD -Path $free -SizeBytes 32MB -Dynamic
    Check 'a disk a VM uses' (Remove-FileSafely $disk @()).reason 'in_use'
    Check 'it is still there' (Test-Path -LiteralPath $disk) $true
    Check 'a parent of another disk' (Remove-FileSafely $parent @()).reason 'vhd_is_parent'
    Check 'a disk nobody uses' (Remove-FileSafely $free @()).ok $true
    Check 'it is gone' (Test-Path -LiteralPath $free) $false
    Check 'a file that is not there' (Remove-FileSafely $free @()).reason 'missing'
    # a VM's own configuration file (named by the VM's ID) is never a leftover while the VM is registered here
    $id = (ConvertTo-GuidText $vm.Id)
    # the VM's real files, where Hyper-V put them (<ConfigurationLocation>\Virtual Machines\<ID>.vmcx and the files beside it)
    $live = @(Get-ChildItem -LiteralPath $vm.ConfigurationLocation -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ($id + '*') -and @('.vmcx', '.vmgs', '.vmrs') -contains $_.Extension.ToLowerInvariant() })
    Check-True 'Hyper-V made the VM''s configuration file' (@($live | Where-Object { $_.Extension -eq '.vmcx' }).Count -ge 1)
    foreach ($f in $live) { Check ('the live ' + $f.Extension + ' of a registered VM is kept') (Get-FileVerdict $f.FullName @()).reason 'in_use' }
    $cfg = @($live | Where-Object { $_.Extension -eq '.vmcx' })[0].FullName
    # a file with the VM's ID in its name that no location of the VM holds is not the VM's: it is not kept for its name alone
    $stray = Join-Path $d ($id + '.vmcx')
    [IO.File]::WriteAllText($stray, 'x')
    Check 'a file named by a registered VM, outside its locations' (Get-FileVerdict $stray @()).ok $true
    Remove-Item -LiteralPath $stray -Force
    $other = Join-Path $d ((New-OpsTestId) + '.vmcx')
    [IO.File]::WriteAllText($other, 'x')
    Check 'a file named by an ID the server lists' (Get-FileVerdict $other @((Split-Path -Leaf $other).Substring(0, 36))).reason 'in_use'
    # The server sends 8-character prefixes in one text. A prefix match only ever keeps a file; it never allows a delete, and it never
    # hides a VM that this host knows by its whole ID.
    $pre = (Split-Path -Leaf $other).Substring(0, 8)
    Check 'a prefix text keeps the file it starts' (Get-FileVerdict $other $pre).reason 'in_use'
    Check 'a prefix text with others keeps it too' (Get-FileVerdict $other ('00000000' + $pre + 'ffffffff')).reason 'in_use'
    $sibling = Join-Path $d ($pre + '-0000-4000-8000-000000000000.vmcx')
    [IO.File]::WriteAllText($sibling, 'x')
    Check 'another ID with the same prefix is kept, not deleted' (Get-FileVerdict $sibling $pre).reason 'in_use'
    Check 'two full IDs sharing a prefix read as that one prefix' (@((ConvertTo-RegisteredSet @(($pre + '-0000-4000-8000-000000000000'), (Split-Path -Leaf $other).Substring(0, 36))) | Select-Object -Unique).Count) 1
    Check 'a prefix of another ID keeps nothing' (Get-FileVerdict $other '00000000ffffffff').reason ''
    Check 'a VM known here by its whole ID is kept whatever the list says' (Get-FileVerdict $cfg '00000000').reason 'in_use'
    # An export copy carries the VM's ID in its name too, but it lies outside every location Hyper-V reports for the VM: it can be rolled back.
    $exportDir = New-HvFolder 'ops-export'
    $copy = Join-Path $exportDir ($id + '.vmcx')
    [IO.File]::WriteAllText($copy, 'x')
    Check 'a staged export copy of a registered VM is not its live file' (Get-FileVerdict $copy @($id)).ok $true
    Check 'the live file of the same VM is still kept' (Get-FileVerdict $cfg @($id)).reason 'in_use'
    Check 'the copy is deleted' (Remove-FileSafely $copy @($id)).ok $true
    Check 'and the VM''s own file is still there' (Test-Path -LiteralPath $cfg) $true
    Check 'an empty list is a list' (Get-FileVerdict $other '').reason ''
    Remove-Item -LiteralPath $sibling -Force
    Check 'a file named by an ID nobody lists' (Remove-FileSafely $other @()).ok $true
    Check 'Get-VmFileUse names the VM and its folder' (@((Get-VmFileUse @()).Ids.Keys) -contains $id) $true
}

# A failed import (or any entry that has ended) is not "still running": Close says it is ended and changes nothing but a hold left
# behind, and an empty list of virtual machines from the server is a list (a rollback with no VM to protect works).
Case 'Close-OpEntry on an entry that has ended says so with its real state and leaves it as it is; a running one is still refused' 'real' {
    $id = New-OpsTestId
    try {
        $steps = @(@{ name = 'check_disks'; title = 'Use the disks'; onFail = 'end' })
        $r = New-OpJournal $id 'import' 'vm_import' '' '' @('vm') ([pscustomobject]@{ path = 'D:\x' }) $steps ('a' * 64) ('b' * 64) ([pscustomobject]@{ stalledLimitSeconds = 3600; ceilingSeconds = 7200 }) 'Nothing yet.'
        $e = $r.entry
        Check 'a fresh entry is not closable' (Get-Stop { Close-OpEntry $id ([int]$e.epoch) $false }).code 'not_closable'
        Set-Prop $e 'state' 'failed'
        Set-Prop $e 'endedAt' (Get-NowText)
        $null = Write-OpEntry $e
        $back = Read-OpEntry $id
        $res = Close-OpEntry $id ([int]$back.epoch) $false
        Check 'it says ended, with the entry''s own state' @($res.state, $res.entry) @('failed', 'ended')
        $after = Read-OpEntry $id
        Check 'the entry is as it was' @($after.state, [int]$after.epoch, [int]$after.revision) @('failed', [int]$back.epoch, [int]$back.revision)
        Check 'a second close says the same' (Close-OpEntry $id ([int]$back.epoch) $false).state 'failed'
        Check 'a stale epoch is still stale' (Get-Stop { Close-OpEntry $id 99 $false }).code 'stale_request'
    } finally { Remove-OpsTestKeys $id }
}
Case 'an empty list of virtual machines from the server is a list, not a missing one' 'pure' {
    $set = ConvertTo-RegisteredSet ''
    Check-True 'it is not null' ($null -ne $set)
    Check 'it has no VM in it' @($set).Count 0
    Check 'a missing list stays null (nothing is undone without it)' ($null -eq (ConvertTo-RegisteredSet $null)) $true
}

# A folder a clustered machine is kept in was listed as unused on the node that does not own it, and on the owner with the same words.
Case 'the leftover list calls no folder unused that a virtual machine of this node or of the cluster is kept in' 'standin' {
    $null = Use-HvLib 'ops'
    # The stand-ins have some of these as functions of their own, which the cases after this one need: they are put back, not removed.
    $names = @('Get-CimInstance', 'Get-Service', 'Get-ClusterResource', 'Get-ClusterParameter', 'Get-FolderRefusal', 'Get-ImportedCopies')
    $before = @{}
    foreach ($f in $names) { if (Test-Path -LiteralPath ('function:\' + $f)) { $before[$f] = (Get-Item -LiteralPath ('function:\' + $f)).ScriptBlock } }
    try {
        $global:LoRoot = New-HvFolder 'leftovers'
        $global:LoOps = @{}
        foreach ($t in @(
                @{ id = 'clustered'; state = 'succeeded'; file = $true }
                @{ id = 'local'; state = 'succeeded'; file = $true }
                @{ id = 'failed'; state = 'failed'; file = $true }
                @{ id = 'onvolume'; state = 'succeeded'; file = $true }
                @{ id = 'emptied'; state = 'succeeded'; file = $false })) {
            $dir = Join-Path $global:LoRoot $t.id
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $dir 'Virtual Machines')
            if ($t.file) { [IO.File]::WriteAllText((Join-Path $dir 'disk.vhdx'), 'x') }
            $global:LoOps[$t.id] = [pscustomobject]@{ state = $t.state; outputs = @([pscustomobject]@{ index = 0; kind = 'folder'; value = $dir; state = 'exists'; leftoverCandidate = $true }) }
        }
        function global:Get-OpSubKeyNames([string]$Sub) { if ($Sub -eq 'Ops') { return @($global:LoOps.Keys | Sort-Object) }; return @() }
        function global:Read-OpEntry([string]$OpId) { return $global:LoOps[$OpId] }
        function global:Get-ImportedCopies { }
        function global:Get-VmFileUse([string[]]$Folders) {
            $roots = @{}; $roots[(Join-Path $global:LoRoot 'local').ToLowerInvariant()] = [pscustomobject]@{ owner = 'x' }
            return @{ Roots = $roots; Ids = @{}; Disk = @{ Files = @{} } }
        }
        function global:Test-ReparseUnder([string]$Path) { return ((Split-Path -Leaf $Path) -eq 'onvolume') }
        function global:Get-FolderRefusal([string]$Path, $Fu, $Ids) { if ((Split-Path -Leaf $Path) -eq 'emptied') { return '' }; return 'csv_delete_refused' }
        function global:Get-CimInstance { [CmdletBinding()] param($Namespace, $ClassName, $Filter) }
        function global:Get-Service { [CmdletBinding()] param($Name) return [pscustomobject]@{ Name = $Name; Status = 'Running' } }
        function global:Get-ClusterResource { [CmdletBinding()] param() return @([pscustomobject]@{ ResourceType = 'Virtual Machine Configuration'; Id = 'clustered' }, [pscustomobject]@{ ResourceType = 'Virtual Machine Configuration'; Id = 'failed' }) }
        function global:Get-ClusterParameter { [CmdletBinding()] param($InputObject, $Name) return [pscustomobject]@{ Value = (Join-Path $global:LoRoot $InputObject.Id) } }
        $rows = @{}
        foreach ($r in @((Get-LeftoverList $null @()).leftovers)) { $rows[[string]$r.opId] = $r }
        Check 'what a finished operation left and a machine is kept in is no leftover' @($rows.Keys | Sort-Object) @('emptied', 'failed', 'onvolume')
        Check 'an unfinished operation''s folder says a machine uses it' @($rows['failed'].reason.EndsWith('A virtual machine uses it.'), $rows['failed'].deletable) @($true, $false)
        Check-True 'files on a cluster shared volume are not called unused' ($rows['onvolume'].reason -notlike '*No virtual machine uses it*')
        Check-True 'an emptied folder is' ($rows['emptied'].reason -like '*No virtual machine uses it.')
    } finally {
        foreach ($f in $names) {
            Remove-Item -LiteralPath ('function:\' + $f) -ErrorAction SilentlyContinue
            if ($before.ContainsKey($f)) { Set-Item -LiteralPath ('function:global:' + $f) -Value $before[$f] }
        }
        $global:LoOps = $null
        $null = Use-HvLib 'hvlib'
    }
}

# Stubs for the two cases below: the journal in memory, and a computer where only what the case says is used. What was there is put back.
function Invoke-LeftoverWorld([scriptblock]$Body) {
    $names = @('Get-CimInstance', 'Get-Service', 'Get-VmFileUse', 'Get-ImportedCopies', 'Get-OpSubKeyNames', 'Read-OpEntry', 'Read-OpJson', 'Test-OpSubKey', 'Set-OpValue', 'Write-OpEntry',
        'Lock-OpJournal', 'Unlock-OpJournal', 'Test-ReparseUnder', 'Get-PathReason', 'Get-FileVerdict', 'Get-SmbBlock')
    $before = @{}
    foreach ($f in $names) { if (Test-Path -LiteralPath ('function:\' + $f)) { $before[$f] = (Get-Item -LiteralPath ('function:\' + $f)).ScriptBlock } }
    try {
        $global:LoRoot = New-HvFolder 'exports'
        $global:LoOps = @{}
        $global:LoStones = @{}
        $global:LoUsed = @()
        function global:Get-OpSubKeyNames([string]$Sub) { if ($Sub -eq 'Ops') { return @($global:LoOps.Keys | Sort-Object) }; if ($Sub -eq 'Tombstones') { return @($global:LoStones.Keys | Sort-Object) }; return @() }
        function global:Read-OpEntry([string]$OpId) { return $global:LoOps[$OpId] }
        function global:Read-OpJson([string]$Sub, [string]$Name) { return $global:LoStones[($Sub -split '\\')[-1]] }
        function global:Test-OpSubKey([string]$Sub) { return $global:LoStones.ContainsKey(($Sub -split '\\')[-1]) }
        function global:Set-OpValue([string]$Sub, [string]$Name, [string]$Text) { $global:LoStones[($Sub -split '\\')[-1]] = (ConvertFrom-Json -InputObject $Text) }
        function global:Write-OpEntry($E) { return $E }
        function global:Lock-OpJournal { return $null }
        function global:Unlock-OpJournal($Mx) { }
        function global:Get-ImportedCopies { }
        function global:Get-CimInstance { [CmdletBinding()] param($Namespace, $ClassName, $Filter) }
        function global:Get-Service { [CmdletBinding()] param($Name) }
        function global:Get-VmFileUse([string[]]$Folders) {
            $roots = @{}; foreach ($u in $global:LoUsed) { $roots[$u.ToLowerInvariant()] = [pscustomobject]@{ owner = 'x' } }
            return @{ Roots = $roots; Ids = @{}; Disk = @{ Files = @{} } }
        }
        function global:Test-ReparseUnder([string]$Path) { return $false }
        function global:Get-PathReason([string]$Path, [bool]$AllowStaging) { return '' }
        function global:Get-FileVerdict([string]$Path, $Ids) { return [pscustomobject]@{ ok = $true; reason = '' } }
        function global:Get-SmbBlock([string]$Path) { return '' }
        & $Body
    } finally {
        foreach ($f in $names) {
            Remove-Item -LiteralPath ('function:\' + $f) -ErrorAction SilentlyContinue
            if ($before.ContainsKey($f)) { Set-Item -LiteralPath ('function:global:' + $f) -Value $before[$f] }
        }
        $global:LoOps = $null
        $global:LoStones = $null
        $null = Use-HvLib 'hvlib'
    }
}
# An export's record as the promote step leaves it: the folder, and the files it wrote.
function New-ExportRecord([string]$Name, [bool]$Recorded) {
    $dir = Join-Path $global:LoRoot $Name
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dir 'Virtual Hard Disks')
    [IO.File]::WriteAllText((Join-Path (Join-Path $dir 'Virtual Hard Disks') 'a.vhdx'), 'disk')
    $o = [pscustomobject]@{ index = 0; kind = 'folder'; value = $dir; state = 'exists'; leftoverCandidate = $false }
    if ($Recorded) { Set-Prop $o 'files' @(Get-ExportFileList $dir) }
    return [pscustomobject]@{ action = 'vm_export'; state = 'succeeded'; vmName = 'web-1'; endedAt = '2026-12-30T10:00:00Z'; outputs = @($o) }
}

Case 'a finished export is listed in Leftovers and deleted only while it holds what the export wrote' 'standin' {
    $null = Use-HvLib 'ops'
    Invoke-LeftoverWorld {
        $global:LoOps['good'] = New-ExportRecord 'good' $true
        $global:LoOps['old'] = New-ExportRecord 'old' $false
        $global:LoOps['added'] = New-ExportRecord 'added' $true
        [IO.File]::WriteAllText((Join-Path $global:LoOps['added'].outputs[0].value 'mine.vhdx'), 'x')
        $global:LoOps['used'] = New-ExportRecord 'used' $true
        $global:LoUsed = @($global:LoOps['used'].outputs[0].value)
        $share = New-ExportRecord 'share' $false
        $rows = @{}
        foreach ($r in @((Get-LeftoverList '' @()).leftovers)) { $rows[[string]$r.opId] = $r }
        Check 'the four exports are listed' @($rows.Keys | Sort-Object) @('added', 'good', 'old', 'used')
        Check 'the reason names the machine and the day' $rows['good'].reason 'The export of web-1 made on 2026-12-30. Delete it when you no longer need it.'
        Check 'which may go' @($rows['good'].deletable, $rows['added'].refusal, $rows['old'].refusal, $rows['used'].refusal) @($true, 'export_changed', 'export_unrecorded', 'in_use')
        Check 'a share is never deleted from' (Get-ExportRefusal ([pscustomobject]@{ path = '\\srv\exports\web-1'; files = @() }) $null @() '') 'export_on_share'
        $done = Remove-Leftovers @('good', 'added', 'old', 'used' | ForEach-Object { [pscustomobject]@{ opId = $_; outputIndex = 0 } }) ''
        Check 'only the whole one went' @($done.deleted | ForEach-Object { $_.opId }) @('good')
        Check 'the others are kept, with why' @($done.kept | ForEach-Object { $_.reason }) @('export_changed', 'export_unrecorded', 'in_use')
        Check 'its folder is gone and the record says so' @((Test-Path -LiteralPath (Join-Path $global:LoRoot 'good')), $global:LoOps['good'].outputs[0].state) @($false, 'gone')
        Check 'the added file is still there' (Test-Path -LiteralPath (Join-Path (Join-Path $global:LoRoot 'added') 'mine.vhdx')) $true
        # An old record's tombstone keeps the export, and deleting it from there forgets it.
        $rec = New-ExportRecord 'stone' $true
        $global:LoStones['stone'] = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject ([pscustomobject]@{ export = (Get-ExportOf $rec) }) -Depth 6)
        Check 'the tombstone''s export is listed' @((Get-LeftoverList '' @()).leftovers | Where-Object { $_.opId -eq 'stone' }).Count 1
        $done = Remove-Leftovers @([pscustomobject]@{ opId = 'stone'; outputIndex = 0 }) ''
        Check 'and deleted' @(@($done.deleted).Count, (Test-Path -LiteralPath (Join-Path $global:LoRoot 'stone')), ($null -eq $global:LoStones['stone'].export)) @(1, $false, $true)
    }
}

Case 'a path two operations left is listed once, and one delete settles both' 'standin' {
    $null = Use-HvLib 'ops'
    Invoke-LeftoverWorld {
        $dir = Join-Path $global:LoRoot 'moved'
        $null = New-Item -ItemType Directory -Force -Path $dir
        foreach ($id in 'first', 'second') {
            $global:LoOps[$id] = [pscustomobject]@{ action = 'vm_move_storage'; state = 'succeeded'; vmId = ''; outputs = @([pscustomobject]@{ index = 0; kind = 'folder'; value = $dir; state = 'exists'; leftoverCandidate = $true }) }
        }
        $rows = @((Get-LeftoverList '' @()).leftovers)
        Check 'one row that names both' @($rows.Count, $rows[0].opId, @($rows[0].also)[0].opId) @(1, 'first', 'second')
        Check 'it waits while either operation does' @((Get-LeftoverList '' @('second')).leftovers)[0].refusal 'peer_inventory_stale'
        $done = Remove-Leftovers @(@($rows[0]) + @($rows[0].also) | ForEach-Object { [pscustomobject]@{ opId = $_.opId; outputIndex = $_.outputIndex } }) ''
        Check 'both are settled' @(@($done.kept).Count, $global:LoOps['first'].outputs[0].state, $global:LoOps['second'].outputs[0].state) @(0, 'gone', 'gone')
    }
}

Case 'the outputs of a finished operation say what is there' 'pure' {
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    . (Join-Path $repo 'server/internal/winmod/hyperv/ops/runner/_hvrun.ps1')
    $here = New-HvFolder 'endstates'
    $rows = @(
        @{ kind = 'plannedVm'; value = 'aaaa'; state = 'planned' }
        @{ kind = 'vm'; value = 'aaaa'; state = 'planned' }
        @{ kind = 'plannedVm'; value = 'bbbb'; state = 'exists' }
        @{ kind = 'folder'; value = $here; state = 'planned' }
        @{ kind = 'folder'; value = (Join-Path $here 'no'); state = 'exists' }
        @{ kind = 'folder'; value = '\\srv\share\web-1'; state = 'planned' }
        @{ kind = 'stagingFolder'; value = $here; state = 'promoted' })
    $e = [pscustomobject]@{ outputs = @($rows | ForEach-Object { [pscustomobject]$_ }) }
    Set-OutputEndStates $e
    Check 'end states' @($e.outputs | ForEach-Object { $_.state }) @('promoted', 'exists', 'gone', 'exists', 'gone', 'exists', 'promoted')
}
