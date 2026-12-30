# Cases for the host side of the pairs (ADR-0115 section 1.2, W3-1b): the helpers the receive's await step and the send's lost-ID rule
# use (hvlib), and op_pair_end (ops), across two hosts the stand-ins model in one process: one table of VMs, two journals.
# Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds. The runner's await step, the release of a waiting
# receive and the lost migration job found again are proven on real Hyper-V by scripts/ci/test-hyperv-runner.ps1 ("pair" cases).

$ErrorActionPreference = 'Stop'
$null = Use-HvLib 'ops'

Case 'a path is inside a folder only when it is the folder or under it, in any case, never by a shared prefix' 'pure' {
    Check 'the folder itself' (Test-PathInside 'D:\VMs\guest' 'D:\VMs\guest\') $true
    Check 'under it, in another case' (Test-PathInside 'd:\vms\GUEST\Virtual Machines' 'D:\VMs\guest') $true
    Check 'a folder that only starts the same' (Test-PathInside 'D:\VMs\guest-2' 'D:\VMs\guest') $false
    Check 'outside' (Test-PathInside 'E:\VMs\guest' 'D:\VMs\guest') $false
    Check 'nothing' (Test-PathInside '' 'D:\VMs') $false
    Check 'a GUID in braces and upper case' (ConvertTo-PlainGuid '{1111AAAA-1111-4111-8111-111111111111}') '1111aaaa-1111-4111-8111-111111111111'
    Check 'no GUID' (ConvertTo-PlainGuid 'not-a-guid') ''
    Check 'null' (ConvertTo-PlainGuid $null) ''
}

Case 'two modeled hosts share one VM table: each sees its own VMs, a move hands one over, a planned VM is here' 'standin' {
    Hyper-V\Reset-StandInHosts
    $dA = New-HvFolder 'pair-a'
    $dB = New-HvFolder 'pair-b'
    try {
        Use-HvModelHost 'A'
        $vm = Hyper-V\New-VM -Name (New-HvName 'pair') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dA
        $id = ([string]$vm.Id).ToLowerInvariant()
        Check 'A has it' (Test-VmHereOrPlanned $id) $true
        Check 'registered on A, in its folder' (Test-VmRegisteredHere $id $dA) 'done'
        Use-HvModelHost 'B'
        Check 'B does not see it' (@(Hyper-V\Get-VM -Id $id -ErrorAction SilentlyContinue).Count) 0
        Check 'B does not have it' (Test-VmHereOrPlanned $id) $false
        Check 'B waits' (Test-VmRegisteredHere $id $dB) 'notdone'
        Hyper-V\Add-StandInPlanned ([guid]$id) 'B'
        Check 'a VM planned on B is here' (Test-VmHereOrPlanned $id) $true
        Check 'a planned VM is not registered yet' (Test-VmRegisteredHere $id $dB) 'notdone'
        # The switch-over: the VM is B's now, its files in B's folder.
        Hyper-V\Move-StandInVm $vm 'B' (Join-Path $dB 'guest')
        Check 'B has it' (Test-VmRegisteredHere $id $dB) 'done'
        Check 'but not in another folder of B' (Test-VmRegisteredHere $id $dA) 'notdone'
        $v = @(Hyper-V\Get-VM -Id $id)[0]
        $v.SecondaryOperationalStatus = @([Microsoft.HyperV.PowerShell.VMOperationalStatus]::MigratingVirtualMachine)
        Check 'a VM Hyper-V is still working on has not arrived' (Test-VmRegisteredHere $id $dB) 'notdone'
        $v.SecondaryOperationalStatus = @()
        Use-HvModelHost 'A'
        Check 'A no longer sees it' (@(Hyper-V\Get-VM -Id $id -ErrorAction SilentlyContinue).Count) 0
        Check 'A does not have it' (Test-VmHereOrPlanned $id) $false
    } finally {
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
    Check 'the single host does not see a modeled host''s VM' (@(Hyper-V\Get-VM -Id $id -ErrorAction SilentlyContinue).Count) 0
}

Case 'a migration job is found by its VM and the step''s startingAt, newest first, on its own host only' 'standin' {
    Hyper-V\Reset-StandInHosts
    try {
        $vm = [guid]::NewGuid()
        $t0 = [datetime]::UtcNow.AddMinutes(-10)
        $old = Hyper-V\Add-StandInMigrationJob $vm $t0.AddMinutes(-5) 'A'
        $first = Hyper-V\Add-StandInMigrationJob $vm $t0.AddMinutes(1) 'A'
        $newest = Hyper-V\Add-StandInMigrationJob $vm $t0.AddMinutes(2) 'A'
        $null = Hyper-V\Add-StandInMigrationJob ([guid]::NewGuid()) $t0.AddMinutes(3) 'A'
        $null = Hyper-V\Add-StandInMigrationJob $vm $t0.AddMinutes(4) 'B'
        Use-HvModelHost 'A'
        Check 'the newest after startingAt' (Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $t0)) $newest
        Check 'not one from before' (Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $t0.AddMinutes(1.5))) $newest
        Check-True 'the older ones exist' ($old -ne $newest -and $first -ne $newest)
        Check 'none after them' (Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $t0.AddMinutes(30))) $null
        Check 'none for another VM' (Find-MigrationJob ([guid]::NewGuid().ToString()) (ConvertTo-TimeText $t0)) $null
        Check 'no startingAt, no job' (Find-MigrationJob $vm.ToString() $null) $null
        # Hyper-V reports TimeSubmitted in whole seconds: a job of the step's own second is the step's, one of the second before is not.
        $sec = [datetime]::new($t0.AddMinutes(20).Ticks - ($t0.AddMinutes(20).Ticks % [TimeSpan]::TicksPerSecond), [DateTimeKind]::Utc)
        $same = Hyper-V\Add-StandInMigrationJob $vm $sec 'A'
        Check 'a job shown in the second startingAt falls in' (Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $sec.AddMilliseconds(600))) $same
        Check 'not a job of the second before' (Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $sec.AddMilliseconds(1600))) $null
        Use-HvModelHost 'B'
        Check-True 'B finds its own' ((Find-MigrationJob $vm.ToString() (ConvertTo-TimeText $t0)) -notin @($old, $first, $newest, $null))
    } finally {
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
}

# A receive's journal entry on the current modeled host, waiting at its await step.
function New-PairReceive([string]$VmId, [string]$Folder) {
    $op = [guid]::NewGuid().ToString()
    $steps = @(@{ name = 'folder'; title = 'Make the folder' }, @{ name = 'await'; title = 'Wait for the virtual machine'; await = $true; onFail = 'end' })
    $r = New-OpJournal $op 'migrate_receive' 'hyperv.vm_migrate_receive' $VmId 'guest' @('vm') ([pscustomobject]@{ vmId = $VmId; folder = $Folder }) $steps 'sha' 'sha' $null 'Waiting.'
    Check 'the receive was made' $r.created $true
    $e = Read-OpEntry $op
    $e.state = 'running'
    @($e.steps)[0].state = 'done'
    @($e.steps)[1].state = 'running'
    $null = Write-OpEntry $e
    return $op
}

Case 'the pair across two modeled hosts: two journals; op_pair_end releases only B''s waiting receive, never one whose VM is there' 'standin' {
    Hyper-V\Reset-StandInHosts
    $dA = New-HvFolder 'pair-end-a'
    $dB = Join-Path (New-HvFolder 'pair-end-b') 'guest'
    try {
        Use-HvModelHost 'A'
        $vm = Hyper-V\New-VM -Name (New-HvName 'pair-end') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dA
        $id = ([string]$vm.Id).ToLowerInvariant()
        $send = [guid]::NewGuid().ToString()
        $null = New-OpJournal $send 'migrate_send' 'hyperv.vm_migrate' $id 'guest' @('vm') ([pscustomobject]@{ vmId = $id }) @(@{ name = 'move'; title = 'Move' }) 'sha' 'sha' $null 'On A.'
        Use-HvModelHost 'B'
        $recv = New-PairReceive $id $dB
        Check 'B''s journal has the receive only' (@(Get-OpSubKeyNames 'Ops')) @($recv)
        Check 'B holds' (Test-OpSubKey ('Hold\' + $recv)) $true
        Check 'not the send' (Get-Stop { Stop-OpPairAwait $send 1 }).code 'not_found'
        Use-HvModelHost 'A'
        Check 'A''s journal has the send only' (@(Get-OpSubKeyNames 'Ops')) @($send)
        Check 'the send is no receive' (Get-Stop { Stop-OpPairAwait $send 1 }).code 'not_waiting'

        # The VM arrived on B (or is arriving, planned): B is never released.
        Use-HvModelHost 'B'
        Hyper-V\Add-StandInPlanned ([guid]$id) 'B'
        Check 'planned on B: vm_arrived' (Get-Stop { Stop-OpPairAwait $recv 1 }).code 'vm_arrived'
        Hyper-V\Remove-StandInPlanned ([guid]$id)
        Hyper-V\Move-StandInVm $vm 'B' $dB
        Check 'registered on B: vm_arrived' (Get-Stop { Stop-OpPairAwait $recv 1 }).code 'vm_arrived'
        Check 'still waiting' ([string](Read-OpEntry $recv).state) 'running'
        Check 'still held' (Test-OpSubKey ('Hold\' + $recv)) $true
        Hyper-V\Move-StandInVm $vm 'A' $dA

        # Back on A: the move did not happen, and B is released.
        Check 'another epoch' (Get-Stop { Stop-OpPairAwait $recv 2 }).code 'stale_request'
        $r = Stop-OpPairAwait $recv 1
        Check 'released' @([string]$r.entry, [string]$r.state, [bool]$r.holdDeleted, [int]$r.epoch) @('released', 'failed', $true, 2)
        $e = Read-OpEntry $recv
        Check 'the entry ended failed' ([string]$e.state) 'failed'
        Check 'the await step failed with pair_ended' @([string]@($e.steps)[1].state, [string]@($e.steps)[1].error.code) @('failed', 'pair_ended')
        Check 'the folder step is as it was' ([string]@($e.steps)[0].state) 'done'
        Check 'B''s hold is gone' (Test-OpSubKey ('Hold\' + $recv)) $false
        Check 'again: what the entry is' @([string](Stop-OpPairAwait $recv 2).entry, [string](Stop-OpPairAwait $recv 2).state) @('ended', 'failed')
        Use-HvModelHost 'A'
        Check 'A''s hold is A''s' (Test-OpSubKey ('Hold\' + $send)) $true
        Check 'A''s entry is untouched' ([string](Read-OpEntry $send).state) 'starting'
    } finally {
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
}

# The receive into <parent>\<name> made both levels, and its release removed the lower one only (rc.61, on the lab).
Case 'a released or rolled back receive takes away every folder it made while it is empty, and none that was there before' 'standin' {
    Hyper-V\Reset-StandInHosts
    $repo = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))
    Import-Module -Name (Join-Path $repo 'server/internal/winmod/hyperv/migrate/src/steps.psm1') -Global -Force -DisableNameChecking
    try {
        Use-HvModelHost 'A'
        $receive = {
            param([string]$Folder)
            $op = New-PairReceive ([guid]::NewGuid().ToString()) $Folder
            $e = Read-OpEntry $op
            Set-Prop $e.params 'networks' @()
            $null = Invoke-Step-migrate_receive-folder $e @($e.steps)[0] $null
            $null = Write-OpEntry $e
            return $op
        }
        $base = New-HvFolder 'made-both'
        $parent = Join-Path $base 'dest'
        $leaf = Join-Path $parent 'guest'
        $op = & $receive $leaf
        Check-True 'the folder was made' (Test-Path -LiteralPath $leaf -PathType Container)
        $null = Stop-OpPairAwait $op 1
        Check 'both levels it made are gone' @((Test-Path -LiteralPath $leaf), (Test-Path -LiteralPath $parent)) @($false, $false)
        Check-True 'the folder that was there stays' (Test-Path -LiteralPath $base -PathType Container)
        $made = @((Read-OpEntry $op).outputs | Where-Object { @('folder', 'madeFolder') -contains [string]$_.kind })
        Check 'what went is recorded' @($made | ForEach-Object { [string]$_.state } | Select-Object -Unique) @('gone')
        Check 'the parent is among it' @($made | Where-Object { [string]$_.value -eq $parent }).Count 1

        # A folder that was there, empty, before the receive is not its own.
        $there = New-HvFolder 'was-there'
        $null = Stop-OpPairAwait (& $receive $there) 1
        Check-True 'an empty folder that was there stays' (Test-Path -LiteralPath $there -PathType Container)

        # Something arrived: its folder and the ones above it stay.
        $arrived = Join-Path (Join-Path $base 'kept') 'guest'
        $op = & $receive $arrived
        [IO.File]::WriteAllText((Join-Path $arrived 'disk.vhdx'), 'x')
        $null = Stop-OpPairAwait $op 1
        Check-True 'a folder with a file stays, and the file' (Test-Path -LiteralPath (Join-Path $arrived 'disk.vhdx'))

        # Roll back.
        $back = Join-Path (Join-Path $base 'back') 'guest'
        $e = Read-OpEntry (& $receive $back)
        Undo-remove_folder $e @($e.steps)[0] $null
        Check 'roll back takes both levels' (Test-Path -LiteralPath (Join-Path $base 'back')) $false
    } finally {
        Remove-Module -Name steps -ErrorAction SilentlyContinue
        Remove-HvModelHosts
        Hyper-V\Reset-StandInHosts
    }
}
