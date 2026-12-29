# Proves the Hyper-V transfer package (ADR-0099, work package WP-T) on a Windows computer with real Hyper-V: export and checkpoint export staged and
# promoted, the import check and the import in place (keeping the ID, with a new ID, with a missing switch mapped or left disconnected, and
# refusing a disk that is outside the folder or another VM's), the storage moves (all files, the configuration alone, one disk, a cancel), and the runner's safe states for a
# stopped runner and a stopped check. It runs the generated scripts of server/internal/winmod/hyperv/transfer/scripts as the agent would,
# so the runner, its scheduled task and the journal are the real ones.
#
# Windows PowerShell 5.1, elevated, on a throwaway computer (the hosted runner): it creates VMs and switches named hvci-*, a scheduled task, a
# folder in Program Files, a registry key under HKLM\SOFTWARE\EasyRMM\HyperV and a service named EasyRMMAgent that never starts, and removes them.
#
#   powershell -File scripts/ci/test-hyperv-transfer.ps1
$ErrorActionPreference = 'Stop'
$here = Join-Path $PSScriptRoot 'hyperv-standins'
. (Join-Path $here 'harness.ps1')
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$base = Join-Path $repo 'server/internal/winmod/hyperv'
$ns = 'root\virtualization\v2'

Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
if ($PSVersionTable.PSEdition -eq 'Core') { throw 'The runner runs in Windows PowerShell 5.1: run this file with powershell.exe.' }
$null = Initialize-HvBackend 'real'
Assert-HvBackend
# A computer with a real agent (or a real runner's journal, folder or task) is not a throwaway: nothing is made, changed or removed there.
$claim = Get-GuardHyperVClaim
if ($claim -ne '') { Write-Host "skipped: $claim"; Remove-HvWork; exit 0 }
$null = Use-HvLib 'ops'
$null = Import-HvFunctions (Join-Path $base 'transfer/src/lib.txt')
# the package's library has a Stop-With of its own (a script that cleans up after itself); the cases use the harness's, which records the refusal and throws
function global:Stop-With($code, $message) {
    $global:HvStopped = @{ code = [string]$code; message = [string]$message }
    throw 'EASYRMM-TEST-STOP'
}

$exportScript = [IO.File]::ReadAllText((Join-Path $base 'transfer/scripts/vm_export.ps1'))
$m = [regex]::Match($exportScript, "\`$HvRunText = .*?FromBase64String\('([^']+)'\)")
if (-not $m.Success) { throw 'vm_export.ps1 carries no runner text; run gen.sh' }
$runText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value))
$runSha = Get-Sha256Text $runText
$global:HvRunSha = $runSha
$work = Join-Path $script:HvWork 'tx'
$null = New-Item -ItemType Directory -Force -Path $work
$runnerDir = Get-RunnerFolder

# ---- helpers
function Show-Entries {
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $x = Read-OpEntry $id
        $st = (@($x.steps) | ForEach-Object { [string]$_.name + '=' + [string]$_.state }) -join ' '
        Write-Host ('    entry ' + $id.Substring(0, 8) + ' ' + [string]$x.kind + ' ' + [string]$x.action + ' ' + [string]$x.state + ' [' + $st + '] error ' + (ConvertTo-Json -InputObject $x.error -Compress -Depth 4))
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
function Wait-State([string]$Id, [string]$State, [int]$Seconds = 180) { Wait-Until "$Id to be $State" { (Get-E $Id).state -eq $State } $Seconds }
function Invoke-Tx([string]$Action, [hashtable]$P) {
    $q = @{ opId = [guid]::NewGuid().ToString() }
    foreach ($k in $P.Keys) { $q[$k] = $P[$k] }
    $r = Invoke-HvScript 'transfer' $Action $q
    return [pscustomobject]@{ r = $r; opId = [string]$q.opId; code = (Get-HvCode $r) }
}
function Start-Tx([string]$Action, [hashtable]$P) {
    $x = Invoke-Tx $Action $P
    if ($x.r.ok -ne $true) { throw "$Action refused: $($x.code): $($x.r.error.message)" }
    Check "$Action starts a record" ([string]$x.r.data.opId) $x.opId
    return $x.opId
}
function Get-Planned { return ,@(Get-CimInstance -Namespace $ns -ClassName Msvm_PlannedComputerSystem -ErrorAction SilentlyContinue) }
function New-TxSwitch([string]$Label) { return (Hyper-V\New-VMSwitch -Name (New-HvName $Label) -SwitchType Private) }
function New-TxVm([string]$Label, [string]$Dir, $Switch = $null, [long]$DiskBytes = 64MB, [bool]$Fixed = $false) {
    $vm = Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $Dir
    $disk = Join-Path (Join-Path $Dir ([string]$vm.Name)) 'disk.vhdx'
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $disk)
    if ($Fixed) { $null = Hyper-V\New-VHD -Path $disk -SizeBytes $DiskBytes -Fixed } else { $null = Hyper-V\New-VHD -Path $disk -SizeBytes $DiskBytes -Dynamic }
    Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
    if ($null -ne $Switch) { Hyper-V\Get-VMNetworkAdapter -VM $vm | Hyper-V\Connect-VMNetworkAdapter -VMSwitch $Switch }
    return (Hyper-V\Get-VM -Id $vm.Id)
}
function Open-Runner {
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
function Get-VmcxIn([string]$Folder) { return ,@(Get-ChildItem -LiteralPath (Join-Path $Folder 'Virtual Machines') -Filter *.vmcx -ErrorAction SilentlyContinue) }
function Remove-VmAndFolderKeepFiles($Vm) {
    if ([string](Hyper-V\Get-VM -Id $Vm.Id).State -ne 'Off') { Hyper-V\Stop-VM -VM $Vm -TurnOff -Force }
    Hyper-V\Remove-VM -VM $Vm -Force
}
# An imported VM's configuration is in the folder it was imported from, so removing the VM deletes it there. It is put back, as it was
# before the first import ($Kept, a copy of the export's "Virtual Machines" folder), for the next one.
function Remove-VmKeepingExport($Vm, [string]$Export, [string]$Kept) {
    Remove-VmAndFolderKeepFiles $Vm
    $dir = Join-Path $Export 'Virtual Machines'
    $null = New-Item -ItemType Directory -Force -Path $dir
    foreach ($f in @(Get-ChildItem -LiteralPath $Kept -Force)) { Copy-Item -LiteralPath $f.FullName -Destination $dir -Recurse -Force }
}
# Where Hyper-V keeps an imported VM's configuration, checkpoints and paging file.
function Get-VmRoots($Vm) {
    return @(@($Vm.ConfigurationLocation, $Vm.SnapshotFileLocation, $Vm.SmartPagingFilePath) | ForEach-Object { ([string]$_).TrimEnd('\').ToLowerInvariant() })
}
function Get-SameRoots([string]$Folder) { $f = $Folder.TrimEnd('\').ToLowerInvariant(); return @($f, $f, $f) }
function Remove-VmAndFolder($Vm) {
    $path = [string]$Vm.Path
    if ([string](Hyper-V\Get-VM -Id $Vm.Id).State -ne 'Off') { Hyper-V\Stop-VM -VM $Vm -TurnOff -Force }
    Hyper-V\Remove-VM -VM $Vm -Force
    Start-Sleep -Milliseconds 500
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
}

# ---- set up: a service that stands in for the agent (so the runner does not clean up after itself)
if (-not (New-GuardStandInAgent)) { Remove-HvWork; exit 0 }
try {
    # A runner left by an earlier proof script (the same pinned text) would keep the runner's mutex and never write its info again: none may be running.
    foreach ($old in @(Get-CimInstance -ClassName Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf('hvrun-', [StringComparison]::OrdinalIgnoreCase) -ge 0 })) { Stop-Process -Id ([int]$old.ProcessId) -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    Remove-OpRegistry
    Initialize-OpRegistry

    # ---- refusals that make no change and write no journal entry
    Case 'refusals before anything is written: a missing request, a staging folder, a folder that is not there, a name that exists, the folder the VM is in, a folder that is not empty' 'real' {
        $dir = New-HvFolder 'tx-ref'
        $vm = New-TxVm 'ref' $dir
        $out = New-HvFolder 'tx-ref-out'
        Check 'export without a VM' (Invoke-Tx 'vm_export' @{ path = $out }).code 'invalid_params'
        Check 'export of a wildcard' (Invoke-Tx 'vm_export' @{ vmId = '*'; vmName = 'x'; path = $out }).code 'not_found'
        Check 'export of a renamed VM' (Invoke-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = 'another name'; path = $out }).code 'vm_renamed'
        Check 'export into a staging folder' (Invoke-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = (Join-Path $out '.easyrmm-partial-3f2a9c1e') }).code 'path_refused'
        Check 'export into a folder that is not there, with no tick to make it' (Invoke-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = (Join-Path $out 'nope') }).code 'folder_missing'
        Check 'export into the Windows folder' (Invoke-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = "$env:SystemRoot\System32" }).code 'path_refused'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $out ([string]$vm.Name))
        Check 'export where the name exists' (Invoke-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = $out }).code 'exists'
        Check 'move into the folder it is in' (Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = [string]$vm.Path }).code 'same_folder'
        Check 'move to a disk root' (Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = ($out.Substring(0, 3)) }).code 'path_refused'
        Check 'move into a folder that is not empty' (Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = $out }).code 'exists'
        Check 'import check of a staging folder' (Invoke-Tx 'import_check' @{ path = (Join-Path $out '.easyrmm-partial-3f2a9c1e') }).code 'staging_path'
        Check 'import of a staging folder' (Invoke-Tx 'vm_import' @{ path = (Join-Path $out '.easyrmm-partial-3f2a9c1e'); vmName = 'x' }).code 'staging_path'
        Check 'import check of a folder with no VM' (Invoke-Tx 'import_check' @{ path = $dir }).code 'not_found'
        Check 'import check of a folder that is not there' (Invoke-Tx 'import_check' @{ path = (Join-Path $out 'nope') }).code 'not_found'
        Check 'no journal entry was written by any refusal' @(Get-OpSubKeyNames 'Ops').Count 0
        Remove-VmAndFolder $vm
    }

    # ---- export (P-T1)
    $exportRoot = New-HvFolder 'tx-exp'
    $srcDir = New-HvFolder 'tx-src'
    $sw1 = New-TxSwitch 'sw1'
    $vmA = New-TxVm 'a' $srcDir $sw1
    $nameA = [string]$vmA.Name
    $idA = ([string]$vmA.Id).ToLowerInvariant()
    $expA = Join-Path $exportRoot 'a'
    $null = New-Item -ItemType Directory -Force -Path $expA
    Case 'export of a VM: staged, finished by Hyper-V, promoted to its name; the staging folder is gone' 'real' {
        $id = Start-Tx 'vm_export' @{ vmId = [string]$vmA.Id; vmName = $nameA; path = $expA; sizeMb = 64 }
        Wait-State $id 'succeeded'
        $e = Get-E $id
        $final = Join-Path $expA $nameA
        Check 'the export is at its name' (Test-Path -LiteralPath $final -PathType Container) $true
        Check 'it holds the configuration' (Get-VmcxIn $final).Count 1
        Check 'and the disk' (Test-Path -LiteralPath (Join-Path $final 'Virtual Hard Disks\disk.vhdx')) $true
        Check 'the staging folder is gone' (Test-Path -LiteralPath (Join-Path $expA ('.easyrmm-partial-' + $id.Substring(0, 8)))) $false
        Check 'both steps are done' @($e.steps | Where-Object { $_.state -eq 'done' }).Count 2
        Check 'the job was journaled and read at JobState 7, ErrorCode 0' @(@($e.steps)[0].job.jobState, @($e.steps)[0].job.errorCode) @(7, 0)
        Check 'the VM was not changed' ([string](Hyper-V\Get-VM -Id $vmA.Id).State) 'Off'
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $id)) $false
        $kinds = (@($e.outputs) | ForEach-Object { [string]$_.kind + ':' + [string]$_.state }) -join ','
        Write-Host "    outputs: $kinds"
        Check 'the staging folder was a recorded output, promoted' (@($e.outputs | Where-Object { $_.kind -eq 'stagingFolder' -and $_.state -eq 'promoted' }).Count -ge 1) $true
        Check 'the final folder was recorded and is not a leftover candidate' (@($e.outputs | Where-Object { $_.kind -eq 'folder' -and $_.leftoverCandidate -eq $false -and $_.value -eq $final }).Count) 1
    }
    Case 'createFolder: an export into a folder that is not there makes the missing levels and writes them down' 'real' {
        $deep = Join-Path $expA 'made\here'
        $x = Invoke-Tx 'vm_export' @{ vmId = [string]$vmA.Id; vmName = $nameA; path = $deep }
        Check 'folder_missing' $x.code 'folder_missing'
        Check 'the refusal says nothing was started' ([bool]$x.r.error.notStarted) $true
        Check-True 'the refusal made nothing' (-not (Test-Path -LiteralPath (Join-Path $expA 'made')))
        $id = Start-Tx 'vm_export' @{ vmId = [string]$vmA.Id; vmName = $nameA; path = $deep; sizeMb = 64; createFolder = $true }
        Wait-State $id 'succeeded'
        Check 'the export is in the made folder' (Test-Path -LiteralPath (Join-Path $deep $nameA) -PathType Container) $true
        Check 'both made levels are recorded' @((Get-E $id).outputs | Where-Object { $_.kind -eq 'madeFolder' }).Count 2
    }
    Case 'a second export to the same place is refused (the name exists), with no record' 'real' {
        $before = @(Get-OpSubKeyNames 'Ops').Count
        Check 'exists' (Invoke-Tx 'vm_export' @{ vmId = [string]$vmA.Id; vmName = $nameA; path = $expA }).code 'exists'
        Check 'no new entry' @(Get-OpSubKeyNames 'Ops').Count $before
    }
    Case 'export of a running VM (the state is captured while it keeps running)' 'real' {
        $dir = New-HvFolder 'tx-run'
        $vm = New-TxVm 'run' $dir
        Hyper-V\Start-VM -VM $vm
        $out = New-HvFolder 'tx-run-out'
        $id = Start-Tx 'vm_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; path = $out; sizeMb = 64 }
        Wait-State $id 'succeeded'
        Check 'it is still running' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
        Check 'the export has the configuration' (Get-VmcxIn (Join-Path $out ([string]$vm.Name))).Count 1
        Remove-VmAndFolder $vm
    }
    Case 'export of a checkpoint' 'real' {
        $dir = New-HvFolder 'tx-ck'
        $vm = New-TxVm 'ck' $dir
        Hyper-V\Set-VM -VM $vm -CheckpointType Standard
        $ck = Hyper-V\Checkpoint-VM -VM $vm -SnapshotName 'before' -Passthru
        $out = New-HvFolder 'tx-ck-out'
        Check 'a checkpoint of nothing' (Invoke-Tx 'checkpoint_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; checkpointId = [guid]::NewGuid().ToString(); path = $out }).code 'not_found'
        $id = Start-Tx 'checkpoint_export' @{ vmId = [string]$vm.Id; vmName = [string]$vm.Name; checkpointId = [string]$ck.Id; path = $out; sizeMb = 64 }
        Wait-State $id 'succeeded'
        $files = Get-VmcxIn (Join-Path $out ([string]$vm.Name))
        Check 'the export has one configuration' $files.Count 1
        Check 'it is the checkpoint, named by the checkpoint''s ID' ([IO.Path]::GetFileNameWithoutExtension($files[0].Name).ToLowerInvariant()) ([string]$ck.Id).ToLowerInvariant()
        Hyper-V\Get-VMSnapshot -VM $vm | Hyper-V\Remove-VMSnapshot
        Remove-VmAndFolder (Hyper-V\Get-VM -Id $vm.Id)
    }

    # ---- the import check
    Case 'import_check with the source still there: the ID is in use, the disk is the folder''s copy, the planned VM is gone' 'real' {
        $x = Invoke-Tx 'import_check' @{ path = (Join-Path $expA $nameA) }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        $d = $x.r.data
        Check 'name' ([string]$d.name) $nameA
        Check 'id' ([string]$d.id).Length 36
        Check 'generation' ([int]$d.generation) 2
        Check 'the ID of the source is registered' $d.idInUse $true
        Check 'one disk, repointed to the copy in the folder' @($d.disks).Count 1
        Check 'repointed' ([string]@($d.disks)[0].state) 'repointed'
        Check 'the path is inside the folder' (([string]@($d.disks)[0].path).StartsWith((Join-Path $expA $nameA), [StringComparison]::OrdinalIgnoreCase)) $true
        Check 'the adapter is listed with its switch present' @(@($d.adapters)[0].switchMissing) @($false)
        Check 'nothing is wrong' @($d.problems).Count 0
        Check 'no planned VM is left' (Get-Planned).Count 0
        $e = Get-E $x.opId
        Check 'the check is in the journal, ended' ([string]$e.state) 'succeeded'
        Check 'its planned VM was written down and is gone' (@($e.outputs | Where-Object { $_.kind -eq 'plannedVm' -and $_.state -eq 'gone' }).Count) 1
        Check 'all three steps are done' @($e.steps | Where-Object { $_.state -eq 'done' }).Count 3
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $x.opId)) $false
        Check 'the same check again is a new record, not an error' (Invoke-Tx 'import_check' @{ path = (Join-Path $expA $nameA) }).code ''
    }
    Case 'import_check by the configuration file, and of a folder with more than one' 'real' {
        $f = (Get-VmcxIn (Join-Path $expA $nameA))[0].FullName
        Check 'by the file' (Invoke-Tx 'import_check' @{ path = $f }).code ''
        $both = New-HvFolder 'tx-two'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $both 'Virtual Machines')
        [IO.File]::WriteAllText((Join-Path $both 'Virtual Machines\11111111-1111-1111-1111-111111111111.vmcx'), 'x')
        [IO.File]::WriteAllText((Join-Path $both 'Virtual Machines\22222222-2222-2222-2222-222222222222.vmcx'), 'x')
        Check 'two configurations' (Invoke-Tx 'import_check' @{ path = $both }).code 'not_supported'
        $bad = New-HvFolder 'tx-bad'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $bad 'Virtual Machines')
        [IO.File]::WriteAllText((Join-Path $bad 'Virtual Machines\33333333-3333-3333-3333-333333333333.vmcx'), 'not a configuration')
        $x = Invoke-Tx 'import_check' @{ path = $bad }
        Check 'a file that is not a configuration is refused by Hyper-V' $x.code 'command_failed'
        Check 'a refusal after the journal write does not say nothing was started' ($null -eq $x.r.error.PSObject.Properties['notStarted']) $true
        Check 'no planned VM is left' (Get-Planned).Count 0
        $e = Get-E $x.opId
        Check 'the failed check ended failed, with its reason' @([string]$e.state, [string]$e.error.code) @('failed', 'command_failed')
        Check 'and its hold is gone' (Test-OpSubKey ('Hold\' + $x.opId)) $false
    }

    # ---- the source is deleted; import in place keeping the ID, with the switch missing (P-T2)
    Remove-VmAndFolder $vmA
    Remove-Variable vmA
    Hyper-V\Remove-VMSwitch -VMSwitch (Hyper-V\Get-VMSwitch -Id $sw1.Id) -Force
    $sw2 = New-TxSwitch 'sw2'
    $importedA = $null
    Case 'import_check with the switch gone shows the adapter and what Hyper-V says; the ID is free' 'real' {
        $x = Invoke-Tx 'import_check' @{ path = (Join-Path $expA $nameA) }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        $d = $x.r.data
        Check 'the ID is free' $d.idInUse $false
        Check 'the disk is the copy in the folder' ([string]@($d.disks)[0].state) 'repointed'
        Check 'the adapter says its switch is missing' @(@($d.adapters)[0].switchMissing) @($true)
        $adapterProblems = @($d.problems | Where-Object { $_.kind -eq 'adapter' })
        Check 'Hyper-V lists the missing switch, by its own number' @($adapterProblems | ForEach-Object { [int]$_.code }) @(33012)
        Check 'no planned VM is left' (Get-Planned).Count 0
    }
    $keptA = Join-Path $script:HvWork 'kept-a'
    Copy-Item -LiteralPath (Join-Path (Join-Path $expA $nameA) 'Virtual Machines') -Destination $keptA -Recurse -Force
    Case 'import in place, keeping the ID, the missing switch mapped to another (P-T2)' 'real' {
        $x = Invoke-Tx 'vm_import' @{ path = (Join-Path $expA $nameA); vmName = $nameA; mode = 'register'; switchId = [string]$sw2.Id }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        $id = $x.opId
        Wait-State $id 'succeeded'
        $e = Get-E $id
        Check 'four steps, all done' @($e.steps | Where-Object { $_.state -eq 'done' }).Count 4
        $vm = Hyper-V\Get-VM -Id ([guid]$idA)
        Check 'registered with the same ID' ([string]$vm.Id).ToLowerInvariant() $idA
        Check 'its disk is the copy in the export folder' ([string]@($vm.HardDrives)[0].Path).StartsWith((Join-Path $expA $nameA), [StringComparison]::OrdinalIgnoreCase) $true
        Check 'its configuration, checkpoints and paging file are in the export folder' (Get-VmRoots $vm) (Get-SameRoots (Join-Path $expA $nameA))
        Check 'its adapter is on the other switch' ([string]@(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].SwitchName) ([string]$sw2.Name)
        Check 'no planned VM is left' (Get-Planned).Count 0
        Check 'the planned VM was written down, then the VM' @(@($e.outputs | Where-Object { $_.kind -eq 'plannedVm' }).Count, @($e.outputs | Where-Object { $_.kind -eq 'vm' }).Count) @(1, 1)
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $id)) $false
        Check 'importing it again keeping the ID is refused up front, with no record' (Invoke-Tx 'vm_import' @{ path = (Join-Path $expA $nameA); vmName = $nameA; mode = 'register' }).code 'exists'
        $script:importedA = $vm
    }
    Case 'import in place with the switch removed and nothing chosen leaves the adapter disconnected' 'real' {
        Remove-VmKeepingExport $script:importedA (Join-Path $expA $nameA) $keptA
        Hyper-V\Remove-VMSwitch -VMSwitch (Hyper-V\Get-VMSwitch -Id $sw2.Id) -Force
        Check 'the switch the VM named is gone' @(Hyper-V\Get-VMSwitch -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'hvci-*' }).Count 0
        $x = Invoke-Tx 'vm_import' @{ path = (Join-Path $expA $nameA); vmName = $nameA; mode = 'register' }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'succeeded'
        $vm = Hyper-V\Get-VM -Id ([guid]$idA)
        Check 'the adapter is not connected to a switch' ([string]@(Hyper-V\Get-VMNetworkAdapter -VM $vm)[0].SwitchName) ''
        $script:importedA = $vm
    }
    Case 'a wrong name typed for the import is refused after the check, and nothing is registered' 'real' {
        Remove-VmKeepingExport $script:importedA (Join-Path $expA $nameA) $keptA
        $x = Invoke-Tx 'vm_import' @{ path = (Join-Path $expA $nameA); vmName = 'some other name'; mode = 'register' }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'failed'
        $e = Get-E $x.opId
        Check 'the reason' ([string]$e.error.code) 'import_changed'
        Check 'no VM was registered' @(Hyper-V\Get-VM -Id ([guid]$idA) -ErrorAction SilentlyContinue).Count 0
        Check 'no planned VM is left' (Get-Planned).Count 0
        Check 'the hold is gone (the entry ended)' (Test-OpSubKey ('Hold\' + $x.opId)) $false
    }

    # ---- a new ID while the source still exists (P-T3), and the disk checks
    $dirB = New-HvFolder 'tx-b'
    $vmB = New-TxVm 'b' $dirB
    $expB = New-HvFolder 'tx-expb'
    $idExpB = Start-Tx 'vm_export' @{ vmId = [string]$vmB.Id; vmName = [string]$vmB.Name; path = $expB; sizeMb = 64 }
    Wait-State $idExpB 'succeeded'
    Case 'import in place with a new ID while the source exists (P-T3)' 'real' {
        $x = Invoke-Tx 'vm_import' @{ path = (Join-Path $expB ([string]$vmB.Name)); vmName = [string]$vmB.Name; mode = 'newId' }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'succeeded'
        $copies = @(Hyper-V\Get-VM | Where-Object { $_.Name -ceq [string]$vmB.Name })
        Check 'two VMs of that name' $copies.Count 2
        $new = @($copies | Where-Object { $_.Id -ne $vmB.Id })[0]
        Check 'the new one has another ID' ([string]$new.Id -ne [string]$vmB.Id) $true
        Check 'its disk is the export folder''s copy, not the source''s' ([string]@($new.HardDrives)[0].Path).StartsWith((Join-Path $expB ([string]$vmB.Name)), [StringComparison]::OrdinalIgnoreCase) $true
        Check 'the source still has its own' ([string]@((Hyper-V\Get-VM -Id $vmB.Id).HardDrives)[0].Path).StartsWith($dirB, [StringComparison]::OrdinalIgnoreCase) $true
        Check 'the new one is kept in the export folder' (Get-VmRoots $new) (Get-SameRoots (Join-Path $expB ([string]$vmB.Name)))
        $e = Get-E $x.opId
        Check 'the planned VM of a new ID was written down once it existed' (@($e.outputs | Where-Object { $_.kind -eq 'plannedVm' }).Count -ge 1) $true
        Check 'no planned VM is left' (Get-Planned).Count 0
        Remove-VmAndFolderKeepFiles $new
    }
    Case 'import_disk_outside: the folder has no copy of the disk, so the one elsewhere on the host is refused' 'real' {
        $dirC = New-HvFolder 'tx-c'
        $vmC = New-TxVm 'c' $dirC
        $expC = New-HvFolder 'tx-expc'
        $idc = Start-Tx 'vm_export' @{ vmId = [string]$vmC.Id; vmName = [string]$vmC.Name; path = $expC; sizeMb = 64 }
        Wait-State $idc 'succeeded'
        $folder = Join-Path $expC ([string]$vmC.Name)
        Remove-Item -LiteralPath (Join-Path $folder 'Virtual Hard Disks\disk.vhdx') -Force
        $chk = Invoke-Tx 'import_check' @{ path = $folder }
        Check 'the check answers, and says the disk is outside' ([string]@($chk.r.data.disks)[0].state) 'outside'
        $x = Invoke-Tx 'vm_import' @{ path = $folder; vmName = [string]$vmC.Name; mode = 'newId' }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'failed'
        $e = Get-E $x.opId
        Check 'the reason' ([string]$e.error.code) 'import_disk_outside'
        Check 'the planned VM was destroyed' (Get-Planned).Count 0
        Check 'nothing was registered but the source' @(Hyper-V\Get-VM | Where-Object { $_.Name -ceq [string]$vmC.Name }).Count 1
        Check 'the source''s disk is untouched' (Test-Path -LiteralPath (Join-Path $dirC ([string]$vmC.Name + '\disk.vhdx'))) $true
        Remove-VmAndFolder $vmC
    }
    Case 'import_disk_outside: a disk another VM uses is refused' 'real' {
        $dirD = New-HvFolder 'tx-d'
        $vmD = New-TxVm 'd' $dirD
        $expD = New-HvFolder 'tx-expd'
        $idd = Start-Tx 'vm_export' @{ vmId = [string]$vmD.Id; vmName = [string]$vmD.Name; path = $expD; sizeMb = 64 }
        Wait-State $idd 'succeeded'
        $folder = Join-Path $expD ([string]$vmD.Name)
        $other = Hyper-V\New-VM -Name (New-HvName 'other') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'tx-other')
        Hyper-V\Add-VMHardDiskDrive -VM $other -Path (Join-Path $folder 'Virtual Hard Disks\disk.vhdx')
        $chk = Invoke-Tx 'import_check' @{ path = $folder }
        Check 'the check says the disk is in use' ([string]@($chk.r.data.disks)[0].state) 'in_use'
        $x = Invoke-Tx 'vm_import' @{ path = $folder; vmName = [string]$vmD.Name; mode = 'newId' }
        Wait-State $x.opId 'failed'
        Check 'the reason' ([string](Get-E $x.opId).error.code) 'import_disk_outside'
        Check 'no planned VM is left' (Get-Planned).Count 0
        Hyper-V\Remove-VM -VM $other -Force
        Remove-VmAndFolder $vmD
    }

    # ---- the storage move (P-T4): a running VM, new folder, both folders recorded
    Case 'storage move of a running VM to another folder (P-T4)' 'real' {
        $dirM = New-HvFolder 'tx-m'
        $vmM = New-TxVm 'm' $dirM
        Hyper-V\Start-VM -VM $vmM
        $dest = Join-Path (New-HvFolder 'tx-mdest') 'moved'
        $x = Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vmM.Id; vmName = [string]$vmM.Name; path = $dest; sizeMb = 64 }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'succeeded'
        $now = Hyper-V\Get-VM -Id $vmM.Id
        Check 'it is still running' ([string]$now.State) 'Running'
        Check 'its disk is in the new folder' ([string]@($now.HardDrives)[0].Path).StartsWith($dest, [StringComparison]::OrdinalIgnoreCase) $true
        Check 'its configuration is in the new folder' (Get-VmcxIn $dest).Count 1
        Check 'the disk file is no longer in the old folder' (Test-Path -LiteralPath (Join-Path $dirM ([string]$vmM.Name + '\disk.vhdx'))) $false
        $e = Get-E $x.opId
        $folders = @($e.outputs | Where-Object { $_.kind -eq 'folder' -and $_.leftoverCandidate -eq $true } | ForEach-Object { [string]$_.value })
        Check 'both folders are recorded as leftover candidates' @($folders | Sort-Object) @(@($dest, (Join-Path $dirM ([string]$vmM.Name))) | Sort-Object)
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $x.opId)) $false
        Check 'a second move to the folder it is in is refused' (Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vmM.Id; vmName = [string]$vmM.Name; path = $dest }).code 'same_folder'
        Remove-VmAndFolder $now
    }

    # ---- W3-4: the configuration alone, with a checkpoint; the disks stay where they are
    Case 'storage move of the configuration alone: a running VM with a checkpoint, its disks do not move' 'real' {
        $dirC = New-HvFolder 'tx-c'
        $vmC = New-TxVm 'c' $dirC
        Hyper-V\Start-VM -VM $vmC
        Hyper-V\Checkpoint-VM -VM $vmC -SnapshotName 'before'
        $disk = [string]@((Hyper-V\Get-VM -Id $vmC.Id).HardDrives)[0].Path
        $dest = Join-Path (New-HvFolder 'tx-cdest') 'config'
        $x = Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vmC.Id; vmName = [string]$vmC.Name; path = $dest; scope = 'config' }
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'succeeded'
        $now = Hyper-V\Get-VM -Id $vmC.Id
        Check 'it is still running' ([string]$now.State) 'Running'
        Check 'its configuration is in the new folder' (Get-VmcxIn $dest).Count 1
        Check 'its disk did not move' ([string]@($now.HardDrives)[0].Path) $disk
        Check 'its checkpoint is still there' @(Hyper-V\Get-VMSnapshot -VM $now).Count 1
        $folders = @((Get-E $x.opId).outputs | Where-Object { $_.kind -eq 'folder' } | ForEach-Object { [string]$_.value })
        Check 'only the new folder is recorded: the old one still holds the disk' $folders @($dest)
        Check 'one disk of a machine with a checkpoint is refused' (Invoke-Tx 'vhd_move' @{ vmId = [string]$vmC.Id; vmName = [string]$vmC.Name; controller = 'scsi'; number = 0; location = 0; diskPath = $disk; path = (Join-Path $dest 'd') }).code 'checkpoint_chain'
        Check 'a cluster shared volume is refused' (Invoke-Tx 'vm_move_storage' @{ vmId = [string]$vmC.Id; vmName = [string]$vmC.Name; path = (Join-Path "$env:SystemDrive\ClusterStorage" 'x') }).code 'csv_path_refused'
        Hyper-V\Get-VMSnapshot -VM $now | Hyper-V\Remove-VMSnapshot
        Wait-Until 'the checkpoint to be merged' { ([string]@((Hyper-V\Get-VM -Id $vmC.Id).HardDrives)[0].Path).EndsWith('.vhdx', [StringComparison]::OrdinalIgnoreCase) } 120
        Remove-VmAndFolder (Hyper-V\Get-VM -Id $vmC.Id)
        if (Test-Path -LiteralPath (Join-Path $dirC ([string]$vmC.Name))) { Remove-Item -LiteralPath (Join-Path $dirC ([string]$vmC.Name)) -Recurse -Force }
    }

    # ---- W3-4: one disk of a running VM
    Case 'move of one disk of a running VM: the other disk and the configuration stay, and nothing of it is a leftover' 'real' {
        $dirV = New-HvFolder 'tx-v'
        $vmV = New-TxVm 'v' $dirV
        $second = Join-Path (Split-Path ([string]@($vmV.HardDrives)[0].Path)) 'data.vhdx'
        $null = Hyper-V\New-VHD -Path $second -SizeBytes 64MB -Dynamic
        Hyper-V\Add-VMHardDiskDrive -VM $vmV -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 1 -Path $second
        Hyper-V\Start-VM -VM $vmV
        $first = [string]@($vmV.HardDrives | Where-Object { [int]$_.ControllerLocation -eq 0 })[0].Path
        $dest = Join-Path (New-HvFolder 'tx-vdest') 'disks'
        $req = @{ vmId = [string]$vmV.Id; vmName = [string]$vmV.Name; controller = 'scsi'; number = 0; location = 1; diskPath = $second; path = $dest; sizeMb = 64 }
        $wrong = $req.Clone(); $wrong.diskPath = $first
        Check 'a drive that holds another disk is refused' (Invoke-Tx 'vhd_move' $wrong).code 'disk_changed'
        $here = $req.Clone(); $here.path = Split-Path $second
        Check 'the folder the disk is in is refused' (Invoke-Tx 'vhd_move' $here).code 'same_folder'
        $x = Invoke-Tx 'vhd_move' $req
        if ($x.r.ok -ne $true) { throw "refused: $($x.code) $($x.r.error.message)" }
        Wait-State $x.opId 'succeeded'
        $now = Hyper-V\Get-VM -Id $vmV.Id
        $paths = @($now.HardDrives | Sort-Object ControllerLocation | ForEach-Object { [string]$_.Path })
        Check 'it is still running' ([string]$now.State) 'Running'
        Check 'the first disk stays and the second is in the new folder' $paths @($first, (Join-Path $dest 'data.vhdx'))
        Check 'the old file is gone' (Test-Path -LiteralPath $second) $false
        Check 'the configuration did not move' ([string]$now.Path) ([string]$vmV.Path)
        $l = Invoke-HvScript 'ops' 'leftovers_list' @{ _registeredVmIds = '' }
        Check 'neither file of the move is offered' @($l.data.leftovers | Where-Object { $_.opId -eq $x.opId }).Count 0
        Check 'the hold is gone' (Test-OpSubKey ('Hold\' + $x.opId)) $false
        Remove-VmAndFolder $now
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    }

    # ---- W3-4: cancel is the storage job's cancel
    Case 'a canceled storage move leaves the VM where it was, and what it began is a leftover that can be deleted' 'real' {
        $dirK = New-HvFolder 'tx-k'
        $vmK = New-TxVm 'k' $dirK $null 4GB $true
        $disk = [string]@($vmK.HardDrives)[0].Path
        $dest = Join-Path (New-HvFolder 'tx-kdest') 'moved'
        $id = Start-Tx 'vm_move_storage' @{ vmId = [string]$vmK.Id; vmName = [string]$vmK.Name; path = $dest; sizeMb = 4200 }
        Wait-Until 'the move job to be running with its ID journaled' { $e = Get-E $id; [string]@($e.steps)[0].state -eq 'running' -and [string]@($e.steps)[0].jobId -ne '' } 60
        $e = Get-E $id
        $r = Invoke-HvScript 'ops' 'job_cancel' @{ jobId = [string]@($e.steps)[0].jobId; opId = $id; epoch = [int]$e.epoch }
        if ($r.ok -ne $true) { throw "cancel refused: $(Get-HvCode $r) $($r.error.message)" }
        Check 'Hyper-V canceled it' ([string]$r.data.outcome) 'canceled'
        Wait-State $id 'interrupted' 120
        $e = Get-E $id
        Check 'the reason' ([string]$e.error.code) 'canceled'
        Check 'the VM still uses its disk' ([string]@((Hyper-V\Get-VM -Id $vmK.Id).HardDrives)[0].Path) $disk
        Check 'the disk is there' (Test-Path -LiteralPath $disk) $true
        $null = Close-OpEntry $id ([int]$e.epoch) $true
        if (Test-Path -LiteralPath $dest) {
            $l = Invoke-HvScript 'ops' 'leftovers_list' @{ _registeredVmIds = '' }
            $mine = @($l.data.leftovers | Where-Object { $_.opId -eq $id -and $_.path -eq $dest })
            Check 'the new folder is offered, and may be deleted' @($mine | Where-Object { $_.deletable -eq $true }).Count 1
            $d = Invoke-HvScript 'ops' 'leftovers_delete' @{ items = ($id + ':' + [string]$mine[0].outputIndex); _registeredVmIds = '' }
            Check 'it is deleted' @($d.data.deleted).Count 1
            Check 'the folder is gone' (Test-Path -LiteralPath $dest) $false
        }
        Remove-VmAndFolder (Hyper-V\Get-VM -Id $vmK.Id)
    }

    # ---- the runner: stopped in the middle of an export, then Resume
    Case 'a runner killed during an export: interrupted at once, nothing starts again, and Resume finishes the export' 'real' {
        $dirR = New-HvFolder 'tx-r'
        $vmR = New-TxVm 'r' $dirR $null 3GB $true
        $out = New-HvFolder 'tx-r-out'
        $id = Start-Tx 'vm_export' @{ vmId = [string]$vmR.Id; vmName = [string]$vmR.Name; path = $out; sizeMb = 3200 }
        Wait-Until 'the export job to be running with its ID journaled' { $e = Get-E $id; [string]@($e.steps)[0].state -eq 'running' -and [string]@($e.steps)[0].jobId -ne '' } 60
        $jobId = [string]@((Get-E $id).steps)[0].jobId
        Stop-Runner
        Open-Runner
        Wait-State $id 'interrupted' 60
        $e = Get-E $id
        Check 'the reason' ([string]$e.error.code) 'runner_stopped'
        Check 'the job step is interrupted, never done' ([string]@($e.steps)[0].state) 'interrupted'
        Check 'promote did not start' ([string]@($e.steps)[1].state) 'pending'
        Check 'the safe state says where it is paused' ([string]$e.safeState.code -like 'write.*') $true
        Check 'the final folder does not exist half written' (Test-Path -LiteralPath (Join-Path $out ([string]$vmR.Name))) $false
        Start-Sleep -Seconds 10
        Check 'a runner that is running again starts nothing for it' ([string](Get-E $id).state) 'interrupted'
        $r = Resume-OpEntry $id ([int]$e.epoch) 'forward' $null $runText $runSha
        Check 'resume answers with the next epoch' ([int]$r.epoch) 2
        Wait-State $id 'succeeded' 300
        Check 'the export is at its name, complete' (Get-VmcxIn (Join-Path $out ([string]$vmR.Name))).Count 1
        Check 'the VM was never changed' ([string](Hyper-V\Get-VM -Id $vmR.Id).State) 'Off'
        Remove-VmAndFolder $vmR
    }

    # ---- import_check stopped after its planned VM was made (the kill case of the brief)
    Case 'an import check that stops after the planned VM exists leaves it recorded, interrupted, and Leftovers can remove it' 'real' {
        $f = (Get-VmcxIn (Join-Path $expB ([string]$vmB.Name)))[0].FullName
        $opId = [guid]::NewGuid().ToString()
        $entry = Start-CheckJournal $opId $f $null
        Set-CheckStep $entry 0 'running'
        $expect = [IO.Path]::GetFileNameWithoutExtension($f)
        # a configuration whose ID is registered is read with a new ID, which is known only once it exists
        $planned = Import-TxPlanned $f (Join-Path (Join-Path $expB ([string]$vmB.Name)) 'Snapshots') $true
        $pid2 = ConvertTo-GuidText ([string]$planned.Name)
        $null = Add-OpOutput $entry 'plannedVm' $pid2 0 $true $null
        $null = Save-OpEntry $entry $false
        # ... and the script that made it is killed here: its entry names a process that is gone
        $e = Get-E $opId
        $e.runner.pid = 999999
        Set-OpValue ('Ops\' + $opId) 'entry' (ConvertTo-Json -InputObject $e -Compress -Depth 12)
        Check 'the planned VM is there' (Get-Planned).Count 1
        Open-Runner
        Wait-State $opId 'interrupted' 60
        $e = Get-E $opId
        Check 'the reason' ([string]$e.error.code) 'runner_stopped'
        Check 'the planned VM is recorded as a leftover candidate' (@($e.outputs | Where-Object { $_.kind -eq 'plannedVm' -and $_.leftoverCandidate -eq $true -and $_.state -ne 'gone' }).Count) 1
        $l = Invoke-HvScript 'ops' 'leftovers_list' @{ _registeredVmIds = '' }
        Check 'Leftovers offers it' (@($l.data.leftovers | Where-Object { $_.kind -eq 'plannedVm' -and $_.path -eq $pid2 }).Count) 1
        Check 'it is destroyed by ID, as a planned VM only' (Remove-TxPlanned $pid2) $true
        Check 'nothing is planned any more' (Get-Planned).Count 0
        Check 'the VM that was imported from is still registered' @(Hyper-V\Get-VM -Id $vmB.Id).Count 1
        $null = Close-OpEntry $opId ([int]$e.epoch) $true
    }

    # ---- roll back of an export whose source no longer exists (the staged files are deletable then)
    Case 'Roll back of an interrupted export deletes the staging folder and leaves the VM alone' 'real' {
        $dirX = New-HvFolder 'tx-x'
        $vmX = New-TxVm 'x' $dirX $null 3GB $true
        $out = New-HvFolder 'tx-x-out'
        $id = Start-Tx 'vm_export' @{ vmId = [string]$vmX.Id; vmName = [string]$vmX.Name; path = $out; sizeMb = 3200 }
        Wait-Until 'the export job to be running' { $e = Get-E $id; [string]@($e.steps)[0].state -eq 'running' -and [string]@($e.steps)[0].jobId -ne '' } 60
        $jobId = [string]@((Get-E $id).steps)[0].jobId
        Stop-Runner
        Open-Runner
        Wait-State $id 'interrupted' 60
        Wait-Until 'the job to end while the entry is interrupted' { -not (Test-JobActive ([int](Read-JobInfo $jobId).jobState)) } 180
        $e = Get-E $id
        $stage = Join-Path $out ('.easyrmm-partial-' + $id.Substring(0, 8))
        Check 'the partial export is in the staging folder' (Test-Path -LiteralPath $stage) $true
        # The staged files are named by the exported VM's own ID, and that VM is still registered: only files at a location Hyper-V reports for it are kept.
        $ids = @()
        $r = Resume-OpEntry $id ([int]$e.epoch) 'rollback' $ids $runText $runSha
        Wait-State $id 'rolled_back' 120
        Check 'the staging folder is gone' (Test-Path -LiteralPath $stage) $false
        Check 'no export was made' (Test-Path -LiteralPath (Join-Path $out ([string]$vmX.Name))) $false
        Check 'the VM''s own disk is untouched' (Test-Path -LiteralPath (Join-Path $dirX ([string]$vmX.Name + '\disk.vhdx'))) $true
        Check 'the VM is still registered' @(Hyper-V\Get-VM -Id $vmX.Id).Count 1
        Remove-VmAndFolder $vmX
    }

    # ---- W3-5: export to a share and import with a copy, over a share of this computer (\\name\share), as the runner reaches it: as SYSTEM
    $shareName = 'hvci-share'
    $shareDir = New-HvFolder 'tx-share'
    $null = New-SmbShare -Name $shareName -Path $shareDir -FullAccess 'Everyone'
    $unc = '\\' + $env:COMPUTERNAME + '\' + $shareName
    # A computer outside a domain may not let SYSTEM in over its own share: found out here, and said, rather than assumed.
    $probe = Join-Path $work 'share-probe.txt'
    $task = 'EasyRMM Hyper-V ci share probe'
    $act = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument ('/c dir "' + $unc + '" > "' + $probe + '" 2>&1 && echo REACHED >> "' + $probe + '"')
    $null = Register-ScheduledTask -TaskName $task -Action $act -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount) -Force
    Start-ScheduledTask -TaskName $task
    Wait-Until 'the share probe to end' { (Get-ScheduledTask -TaskName $task).State -ne 'Running' -and (Test-Path -LiteralPath $probe) } 60
    Start-Sleep -Seconds 2
    Unregister-ScheduledTask -TaskName $task -Confirm:$false
    $reached = [bool](Select-String -LiteralPath $probe -SimpleMatch 'REACHED' -Quiet)
    if (-not $reached) {
        Write-Host ('skip [real] the share cases: SYSTEM cannot reach ' + $unc + ' here: ' + ((Get-Content -LiteralPath $probe) -join ' '))
        $script:HvCounts.skip++
    } else {
        $shareOut = Join-Path $shareDir 'exports'
        $null = New-Item -ItemType Directory -Force -Path $shareOut
        $copyRoot = New-HvFolder 'tx-copy'
        $dirS = New-HvFolder 'tx-s'
        $vmS = New-TxVm 's' $dirS
        $nameS = [string]$vmS.Name
        $exported = Join-Path $shareOut $nameS
        $copyParams = @{ path = ($unc + '\exports\' + $nameS); vmName = $nameS; mode = 'copy'; destination = $copyRoot; idMode = 'newId'; _requireEncryption = $false }
        function Set-Manifest($Change) {
            $file = Join-Path $exported 'easyrmm-export.json'
            $m = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            & $Change $m
            [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $m -Depth 5))
        }
        function Get-DiskRow($Manifest) { return @($Manifest.files | Where-Object { $_.path -like '*.vhdx' })[0] }
        # a copy that stops at a step is rolled back, and then nothing of it is on this computer
        function Assert-CopyRolledBack([string]$Id, [string]$Code) {
            Wait-State $Id 'interrupted' 300
            $e = Get-E $Id
            Check 'the reason' ([string]$e.error.code) $Code
            $null = Resume-OpEntry $Id ([int]$e.epoch) 'rollback' @() $runText $runSha
            Wait-State $Id 'rolled_back' 180
            Check 'no file of the copy is left' @(Get-ChildItem -LiteralPath $copyRoot -Recurse -File -Force -ErrorAction SilentlyContinue).Count 0
            Check 'nothing is planned' (Get-Planned).Count 0
        }

        Case 'export to a share: staged, a manifest with a SHA-256 of every file, promoted' 'real' {
            $id = Start-Tx 'vm_export_share' @{ vmId = [string]$vmS.Id; vmName = $nameS; path = ($unc + '\exports'); sizeMb = 64; _requireEncryption = $false }
            Wait-State $id 'succeeded' 300
            $m = [IO.File]::ReadAllText((Join-Path $exported 'easyrmm-export.json')) | ConvertFrom-Json
            Check 'the manifest names the VM' ([string]$m.vmId) ([string]$vmS.Id)
            $row = Get-DiskRow $m
            Check 'the hash is the disk''s' ([string]$row.sha256) ((Get-FileHash -LiteralPath (Join-Path $exported $row.path) -Algorithm SHA256).Hash.ToLowerInvariant())
            Check 'the staging folder is gone' @(Get-ChildItem -LiteralPath $shareOut -Force | Where-Object { $_.Name -like '.easyrmm-partial-*' }).Count 0
        }
        Case 'a share over an unencrypted connection is refused when encryption is required' 'real' {
            Check 'share_unencrypted' (Invoke-Tx 'import_share_check' @{ path = $copyParams.path; _requireEncryption = $true }).code 'share_unencrypted'
        }
        Case 'the check of an export on a share' 'real' {
            $r = (Invoke-Tx 'import_share_check' @{ path = $copyParams.path; _requireEncryption = $false }).r
            Check 'it is read' ([bool]$r.ok) $true
            Check 'its ID is in use on this computer' ([bool]$r.data.idInUse) $true
            Check 'nothing is missing' @($r.data.missing).Count 0
        }
        Case 'import with a copy: copied, verified, registered with a new ID' 'real' {
            $id = Start-Tx 'vm_import' $copyParams
            Wait-State $id 'succeeded' 400
            $new = @(Hyper-V\Get-VM -Name $nameS | Where-Object { $_.Id -ne $vmS.Id })
            Check 'one new VM' $new.Count 1
            Check 'its disk is the copy' ([string]@($new[0].HardDrives)[0].Path).StartsWith($copyRoot) $true
            Check 'its configuration, checkpoints and paging file are with the copy' (Get-VmRoots $new[0]) (Get-SameRoots (Join-Path $copyRoot $nameS))
            Check 'no copied file of the exported ID is left' @(Get-ChildItem -LiteralPath (Join-Path $copyRoot $nameS) -Recurse -File -Force | Where-Object { $_.BaseName -eq [string]$vmS.Id }).Count 0
            Check 'the new machine''s configuration is there' @(Get-ChildItem -LiteralPath (Join-Path $copyRoot $nameS) -Recurse -File -Force | Where-Object { $_.BaseName -eq [string]$new[0].Id -and $_.Extension -eq '.vmcx' }).Count 1
            Hyper-V\Remove-VM -VM $new[0] -Force
            foreach ($f in @(Get-ChildItem -LiteralPath $copyRoot -Recurse -File -Force)) { Remove-Item -LiteralPath $f.FullName -Force }
            foreach ($d in @(Get-ChildItem -LiteralPath $copyRoot -Force)) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
        }
        Case 'createFolder: a missing destination is refused without it, made with it, and a rolled back copy takes it away' 'real' {
            $missing = Join-Path $copyRoot 'new\level'
            $q = $copyParams.Clone(); $q.destination = $missing
            Check 'folder_missing' (Invoke-Tx 'vm_import' $q).code 'folder_missing'
            $saved = [IO.File]::ReadAllText((Join-Path $exported 'easyrmm-export.json'))
            Set-Manifest { param($m) (Get-DiskRow $m).sha256 = ('0' * 64) }
            $q.createFolder = $true
            Assert-CopyRolledBack (Start-Tx 'vm_import' $q) 'import_hash_mismatch'
            Check-True 'the made folders are gone' (-not (Test-Path -LiteralPath (Join-Path $copyRoot 'new')))
            [IO.File]::WriteAllText((Join-Path $exported 'easyrmm-export.json'), $saved)
        }
        $manifestFile = Join-Path $exported 'easyrmm-export.json'
        Case 'a file whose size is not the manifest''s is refused before anything is copied' 'real' {
            $saved = [IO.File]::ReadAllText($manifestFile)
            Set-Manifest { param($m) $r = Get-DiskRow $m; $r.size = [long]$r.size + 1 }
            Check 'import_size_mismatch' (Invoke-Tx 'vm_import' $copyParams).code 'import_size_mismatch'
            [IO.File]::WriteAllText($manifestFile, $saved)
        }
        Case 'a copy whose checksum differs stops at verify and rolls back' 'real' {
            $saved = [IO.File]::ReadAllText($manifestFile)
            Set-Manifest { param($m) (Get-DiskRow $m).sha256 = ('0' * 64) }
            Assert-CopyRolledBack (Start-Tx 'vm_import' $copyParams) 'import_hash_mismatch'
            [IO.File]::WriteAllText($manifestFile, $saved)
        }
        Case 'a broken disk stops at verify and rolls back' 'real' {
            $saved = [IO.File]::ReadAllText($manifestFile)
            $m = $saved | ConvertFrom-Json
            $disk = Join-Path $exported (Get-DiskRow $m).path
            $good = $disk + '.good'
            [IO.File]::Move($disk, $good)
            $junk = New-Object byte[] 1048576
            (New-Object Random 7).NextBytes($junk)
            [IO.File]::WriteAllBytes($disk, $junk)
            Set-Manifest { param($m) $r = Get-DiskRow $m; $r.size = [long]$junk.Length; $r.sha256 = (Get-FileHash -LiteralPath $disk -Algorithm SHA256).Hash.ToLowerInvariant() }
            Assert-CopyRolledBack (Start-Tx 'vm_import' $copyParams) 'vhd_invalid'
            [IO.File]::Delete($disk)
            [IO.File]::Move($good, $disk)
            [IO.File]::WriteAllText($manifestFile, $saved)
        }
        Case 'Roll back of an export to a share deletes nothing outside its own folder, and nothing at all while the folder holds a link' 'real' {
            $dirY = New-HvFolder 'tx-y'
            $vmY = New-TxVm 'y' $dirY $null 3GB $true
            $outside = New-HvFolder 'tx-outside'
            [IO.File]::WriteAllText((Join-Path $outside 'canary.txt'), 'keep')
            [IO.File]::WriteAllText((Join-Path $shareOut 'sibling.txt'), 'keep')
            $id = Start-Tx 'vm_export_share' @{ vmId = [string]$vmY.Id; vmName = [string]$vmY.Name; path = ($unc + '\exports'); sizeMb = 3200; _requireEncryption = $false }
            Wait-Until 'the export job to be running' { $e = Get-E $id; [string]@($e.steps)[0].state -eq 'running' -and [string]@($e.steps)[0].jobId -ne '' } 90
            $jobId = [string]@((Get-E $id).steps)[0].jobId
            Stop-Runner
            Open-Runner
            Wait-State $id 'interrupted' 60
            Wait-Until 'the job to end' { -not (Test-JobActive ([int](Read-JobInfo $jobId).jobState)) } 300
            $stage = Join-Path $shareOut ('.easyrmm-partial-' + $id.Substring(0, 8))
            $link = Join-Path $stage 'link'
            $null = cmd.exe /c mklink /J $link $outside
            $e = Get-E $id
            $null = Resume-OpEntry $id ([int]$e.epoch) 'rollback' @() $runText $runSha
            Wait-State $id 'interrupted' 120
            $e = Get-E $id
            Check 'refused for the link' ([string]$e.error.code) 'share_path_refused'
            Check 'the staged files are still there' (@(Get-ChildItem -LiteralPath (Join-Path $stage 'a1') -Recurse -File).Count -ge 1) $true
            Check 'the canary is there' (Test-Path -LiteralPath (Join-Path $outside 'canary.txt')) $true
            $null = cmd.exe /c rmdir $link
            $null = Resume-OpEntry $id ([int]$e.epoch) 'rollback' @() $runText $runSha
            Wait-State $id 'rolled_back' 180
            Check 'the staging folder is gone' (Test-Path -LiteralPath $stage) $false
            Check 'the canary is there' (Test-Path -LiteralPath (Join-Path $outside 'canary.txt')) $true
            Check 'the file beside it is there' (Test-Path -LiteralPath (Join-Path $shareOut 'sibling.txt')) $true
            Check 'the earlier export is there' (Test-Path -LiteralPath $manifestFile) $true
            Remove-VmAndFolder $vmY
        }
        Remove-VmAndFolder $vmS
    }

    Remove-VmAndFolder $vmB
} finally {
    Remove-SmbShare -Name 'hvci-share' -Force -ErrorAction SilentlyContinue
    Remove-GuardStandInAgent
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'EasyRMM Hyper-V *' })) { Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue }
    $info = $null
    try { $info = Read-OpJson '' 'Runner' } catch { $info = $null }
    if ($null -ne $info) { Stop-Process -Id ([int]$info.pid) -Force -ErrorAction SilentlyContinue }
    foreach ($ps in (Get-Planned)) { try { $null = Remove-TxPlanned ([string]$ps.Name) } catch { $null = $_ } }
    foreach ($f in @(Get-ChildItem -LiteralPath $runnerDir -File -ErrorAction SilentlyContinue)) { $null = Remove-OwnFile $f.FullName }
    $null = Remove-OwnFile $runnerDir
    Remove-OpRegistry
    $left = @(Remove-HvReal)
    foreach ($x in $left) { Write-Host "LEFT BEHIND: $x"; $script:HvCounts.fail++ }
    Remove-HvWork
}

$c = $script:HvCounts
Write-Host "transfer proofs: $($c.pass) passed, $($c.fail) failed, $($c.skip) skipped"
if ($c.pass + $c.fail -lt 1) { Write-Host 'no case ran'; exit 1 }
if ($c.fail -gt 0) { exit 1 }
exit 0
