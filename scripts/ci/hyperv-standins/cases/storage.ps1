# Cases for the Hyper-V virtual disk scripts (ADR-0099, WP-ST): the generated files in server/internal/winmod/hyperv/storage/scripts, run with
# their parameters on standard input through Invoke-HvScript (harness.ps1). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1.
#
# Every case is 'real': a hosted runner has real Hyper-V, creates and merges real VHDX files, and runs VMs that have no operating system. The
# seven actions that write or change a disk start an operation, and the SYSTEM runner (armed by the script itself, as on a host) does the work,
# so a case starts the operation, waits for its journal entry to end, and then looks at the file. The runner removes itself when it is idle and no
# EasyRMM agent service exists. Operations run in Windows PowerShell 5.1 only: that is the runner's host, and its proofs run there.
#
# The work folder is on the system drive, not on the runner's temp drive: the free-space reserve (20 GiB or 10 percent) would refuse every
# write on a small temp drive.

$ErrorActionPreference = 'Stop'
$stEdition = [string]$PSVersionTable.PSEdition
$stRoot = Join-Path ([Environment]::GetEnvironmentVariable('SystemDrive') + '\') ('hvci-st-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
if ($script:HvBackend -eq 'real') { $null = New-Item -ItemType Directory -Force -Path $stRoot }
# Operations run through the SYSTEM runner: see Start-HvRunnerWorld (removed at the end of this file and, after a stop, by the run).
if ($script:HvClean -and $stEdition -ne 'Core') { Start-HvRunnerWorld }

function Invoke-St([string]$Action, [hashtable]$Q) { return (Invoke-HvScript 'storage' $Action $Q) }
function Start-StOp([string]$Action, [hashtable]$Q) {
    $Q['opId'] = [guid]::NewGuid().ToString()
    return (Invoke-St $Action $Q)
}
function Wait-StOp($R, [int]$Seconds = 240) {
    if ($R.ok -ne $true) { throw "the start was refused: $($R.error.code): $($R.error.message)" }
    $id = [string]$R.data.opId
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $e = Read-OpEntry $id
        if ($null -ne $e -and @('succeeded', 'failed', 'canceled', 'interrupted', 'rolled_back') -contains [string]$e.state) { return $e }
        if ([datetime]::UtcNow -ge $Until) { throw "operation $id did not end; state $([string]$e.state)" }
        Start-Sleep -Milliseconds 700
    }
}
function Complete-StOp([string]$Action, [hashtable]$Q) {
    $e = Wait-StOp (Start-StOp $Action $Q)
    if ([string]$e.state -ne 'succeeded') { throw "$Action ended $([string]$e.state): $(ConvertTo-Json -InputObject $e.error -Compress -Depth 4)" }
    return $e
}
function Get-StPath([string]$Name) { return (Join-Path $stRoot $Name) }
function New-StVm([int]$Generation = 2) {
    $dir = New-HvFolder 'st-vm'
    return (Hyper-V\New-VM -Name (New-HvName 'st') -Generation $Generation -MemoryStartupBytes 64MB -NoVHD -Path $dir)
}
function New-StDisk([string]$Name, [long]$Bytes = 64MB) {
    $f = Get-StPath $Name
    $null = Hyper-V\New-VHD -Path $f -SizeBytes $Bytes -Dynamic
    return $f
}
function Assert-StCode([string]$What, $R, [string]$Code) { Check "$What" (Get-HvCode $R) $Code }
function Assert-StOk([string]$What, $R) { if ($R.ok -ne $true) { throw "$What refused: $($R.error.code): $($R.error.message)" } }
$stNoIds = ''

Case 'every refusal comes before any write: a bad kind of file, a staging folder, a link, a missing folder, a name that is there, no room' 'real' {
    Assert-StCode 'a text file' (Start-StOp 'vhd_create' @{ path = (Get-StPath 'a.txt'); type = 'dynamic'; sizeMiB = 8 }) 'file_type'
    Assert-StCode 'no operation ID' (Invoke-St 'vhd_create' @{ path = (Get-StPath 'a.vhdx'); type = 'dynamic'; sizeMiB = 8 }) 'invalid_params'
    Assert-StCode 'a staging folder' (Start-StOp 'vhd_create' @{ path = (Join-Path (Get-StPath '.easyrmm-partial-abcd1234') 'a.vhdx'); type = 'dynamic'; sizeMiB = 8 }) 'path_refused'
    $target = New-HvFolder 'st-target'
    $link = Get-StPath 'link'
    cmd.exe /c mklink /J "`"$link`"" "`"$target`"" | Out-Null
    Assert-StCode 'a folder reached through a link' (Start-StOp 'vhd_create' @{ path = (Join-Path $link 'a.vhdx'); type = 'dynamic'; sizeMiB = 8 }) 'path_refused'
    Assert-StCode 'a folder that is not there' (Start-StOp 'vhd_create' @{ path = (Join-Path (Get-StPath 'nowhere') 'a.vhdx'); type = 'dynamic'; sizeMiB = 8 }) 'not_found'
    $there = New-StDisk 'there.vhdx'
    Assert-StCode 'a name that is there' (Start-StOp 'vhd_create' @{ path = $there; type = 'dynamic'; sizeMiB = 8 }) 'exists'
    Assert-StCode 'a fixed disk of 60 TiB' (Start-StOp 'vhd_create' @{ path = (Get-StPath 'huge.vhdx'); type = 'fixed'; sizeMiB = 62914560 }) 'insufficient_space'
    Assert-StCode 'a .vhd above 2040 GB' (Start-StOp 'vhd_create' @{ path = (Get-StPath 'big.vhd'); type = 'dynamic'; sizeMiB = 3000000 }) 'not_supported'
    Assert-StCode 'a differencing disk with no parent file' (Start-StOp 'vhd_create' @{ path = (Get-StPath 'd.vhdx'); type = 'differencing'; parentPath = (Get-StPath 'none.vhdx') }) 'parent_missing'
    Check 'nothing was written' (Test-Path -LiteralPath (Get-StPath 'huge.vhdx')) $false
    Check 'no staging folder was left' @(Get-ChildItem -LiteralPath $stRoot -Force -Directory | Where-Object { $_.Name.StartsWith('.easyrmm-partial-') }).Count 0
    # an open operation that names the file: nothing else touches it meanwhile
    $busyId = [guid]::NewGuid().ToString()
    $null = New-OpJournal $busyId 'write' 'vhd_create' '' '' @('disk') ([pscustomobject]@{ path = (Get-StPath 'busy.vhdx') }) @() '' '' $null 'test'
    try { Assert-StCode 'a file another operation is writing' (Start-StOp 'vhd_create' @{ path = (Get-StPath 'busy.vhdx'); type = 'dynamic'; sizeMiB = 8 }) 'vhd_busy' } finally {
        Remove-OpSubKey ('Ops\' + $busyId)
        Remove-HostHold $busyId
    }
}

if ($stEdition -ne 'Core') {
    Case 'create: a dynamic disk, a fixed disk and a .vhd, each through the runner, staged and then moved to its name' 'real' {
        $dyn = Get-StPath 'dyn.vhdx'
        $q = @{ opId = [guid]::NewGuid().ToString(); path = $dyn; type = 'dynamic'; sizeMiB = 64 }
        $r = Invoke-St 'vhd_create' $q
        Assert-StOk 'create' $r
        Check 'it was started, not finished' $r.data.alreadyStarted $false
        Check 'the audit has the new disk' ($r.data.new -match 'dyn.vhdx') $true
        $e = Wait-StOp $r
        Check 'the operation succeeded' ([string]$e.state) 'succeeded'
        Check 'both steps are done' (@($e.steps | Where-Object { $_.state -eq 'done' }).Count) 2
        $v = Hyper-V\Get-VHD -Path $dyn
        Check 'dynamic' ([string]$v.VhdType) 'Dynamic'
        Check 'size' ([long]$v.Size) (64MB)
        Check 'the staging folder is gone' @(Get-ChildItem -LiteralPath $stRoot -Force -Directory | Where-Object { $_.Name.StartsWith('.easyrmm-partial-') }).Count 0
        $again = Invoke-St 'vhd_create' $q
        Assert-StOk 'the same operation ID again' $again
        Check 'the same ID starts nothing a second time' $again.data.alreadyStarted $true
        $null = Complete-StOp 'vhd_create' @{ path = (Get-StPath 'fix.vhdx'); type = 'fixed'; sizeMiB = 32 }
        $f = Hyper-V\Get-VHD -Path (Get-StPath 'fix.vhdx')
        Check 'fixed' ([string]$f.VhdType) 'Fixed'
        $null = Complete-StOp 'vhd_create' @{ path = (Get-StPath 'old.vhd'); type = 'dynamic'; sizeMiB = 16 }
        Check 'a .vhd' ([string](Hyper-V\Get-VHD -Path (Get-StPath 'old.vhd')).VhdFormat) 'VHD'
    }
    Case 'copy and convert: the original stays, the new disk has the new type and kind, and a differencing disk is not copied' 'real' {
        $src = New-StDisk 'src.vhdx'
        $null = Complete-StOp 'vhd_copy' @{ sizeMiB = 64; path = $src; target = (Get-StPath 'src-copy.vhdx') }
        Check 'the copy is dynamic' ([string](Hyper-V\Get-VHD -Path (Get-StPath 'src-copy.vhdx')).VhdType) 'Dynamic'
        Check 'the original is there' (Test-Path -LiteralPath $src) $true
        $null = Complete-StOp 'vhd_convert' @{ sizeMiB = 64; path = $src; target = (Get-StPath 'src-fixed.vhd'); type = 'fixed' }
        $c = Hyper-V\Get-VHD -Path (Get-StPath 'src-fixed.vhd')
        Check 'converted to fixed' ([string]$c.VhdType) 'Fixed'
        Check 'converted to .vhd' ([string]$c.VhdFormat) 'VHD'
        Assert-StCode 'a name that is there' (Start-StOp 'vhd_copy' @{ sizeMiB = 64; path = $src; target = (Get-StPath 'src-copy.vhdx') }) 'exists'
        Assert-StCode 'another kind of file' (Start-StOp 'vhd_copy' @{ sizeMiB = 64; path = $src; target = (Get-StPath 'src-x.vhd') }) 'file_type'
        Assert-StCode 'a disk that needs more room than the request reserved' (Start-StOp 'vhd_convert' @{ sizeMiB = 1; path = $src; target = (Get-StPath 'toosmall.vhdx'); type = 'fixed' }) 'size_changed'
        $diff = Get-StPath 'src-child.vhdx'
        $null = Hyper-V\New-VHD -Path $diff -ParentPath $src -Differencing
        Assert-StCode 'a differencing disk' (Start-StOp 'vhd_copy' @{ sizeMiB = 64; path = $diff; target = (Get-StPath 'diff-copy.vhdx') }) 'vhd_differencing'
        $null = Complete-StOp 'vhd_convert' @{ sizeMiB = 64; path = $diff; target = (Get-StPath 'flat.vhdx'); type = 'dynamic' }
        Check 'a differencing disk converted is independent' ([string](Hyper-V\Get-VHD -Path (Get-StPath 'flat.vhdx')).VhdType) 'Dynamic'
    }
    Case 'compact, expand and shrink a disk nothing uses; and the refusals' 'real' {
        $d = New-StDisk 'size.vhdx' 128MB
        $null = Complete-StOp 'vhd_compact' @{ path = $d; mode = 'pretrimmed' }
        $null = Complete-StOp 'vhd_compact' @{ path = $d; mode = 'prezeroed' }
        Assert-StCode 'a fixed disk is not compacted' (Start-StOp 'vhd_compact' @{ path = (Get-StPath 'fix.vhdx'); mode = 'pretrimmed' }) 'not_dynamic'
        Assert-StCode 'not larger' (Start-StOp 'vhd_expand' @{ path = $d; sizeMiB = 128 }) 'not_larger'
        $null = Complete-StOp 'vhd_expand' @{ path = $d; sizeMiB = 256 }
        Check 'expanded' ([long](Hyper-V\Get-VHD -Path $d).Size) (256MB)
        Assert-StCode 'not smaller' (Start-StOp 'vhd_shrink' @{ path = $d; sizeMiB = 256 }) 'not_smaller'
        # a disk with no partition has no minimum size Hyper-V can name: the shrink is refused before anything is started
        Assert-StCode 'an empty disk cannot be shrunk' (Start-StOp 'vhd_shrink' @{ path = $d; sizeMiB = 128 }) 'below_minimum'
        Check 'the disk keeps its size' ([long](Hyper-V\Get-VHD -Path $d).Size) (256MB)
        Assert-StCode 'a .vhd is not shrunk' (Start-StOp 'vhd_shrink' @{ path = (Get-StPath 'old.vhd'); sizeMiB = 8 }) 'file_type'
    }
    Case 'a parent in the folder: delete and merge are refused while another disk depends on it, and a merge puts the child into its parent' 'real' {
        $parent = New-StDisk 'par.vhdx'
        $c1 = Get-StPath 'par-c1.vhdx'
        $c2 = Get-StPath 'par-c2.vhdx'
        $null = Complete-StOp 'vhd_create' @{ path = $c1; type = 'differencing'; parentPath = $parent }
        $null = Complete-StOp 'vhd_create' @{ path = $c2; type = 'differencing'; parentPath = $parent }
        Check 'the child is differencing' ([string](Hyper-V\Get-VHD -Path $c1).VhdType) 'Differencing'
        $g = Invoke-St 'vhd_get' @{ path = $c1 }
        Assert-StOk 'get' $g
        Check 'the chain has the child and its parent' @($g.data.chain).Count 2
        Assert-StCode 'the parent is deleted' (Invoke-St 'vhd_delete' @{ path = $parent; _registeredVmIds = $stNoIds }) 'vhd_is_parent'
        Check 'the parent is kept' (Test-Path -LiteralPath $parent) $true
        Assert-StCode 'a merge into a parent that has another child' (Start-StOp 'vhd_merge' @{ path = $c1 }) 'vhd_is_parent'
        Assert-StCode 'a disk that is not a differencing disk' (Start-StOp 'vhd_merge' @{ path = $parent }) 'not_differencing'
        $del = Invoke-St 'vhd_delete' @{ path = $c2; _registeredVmIds = $stNoIds }
        Assert-StOk 'the second child, which nothing depends on, is deleted' $del
        Check 'it is gone' (Test-Path -LiteralPath $c2) $false
        $before = [long](Hyper-V\Get-VHD -Path $parent).FileSize
        $null = Complete-StOp 'vhd_merge' @{ path = $c1 }
        Check 'the parent is a valid disk' ([bool](Hyper-V\Test-VHD -Path $parent)) $true
        Write-Host ("    after the merge the child file is there: {0}; the parent's file size went from {1} to {2}" -f (Test-Path -LiteralPath $c1), $before, [long](Hyper-V\Get-VHD -Path $parent).FileSize)
    }
}

Case 'a VM''s drives: attach on the next free SCSI slot, refuse a disk that is in use, detach, and never the boot disk' 'real' {
    $vm = New-StVm 2
    $a = New-StDisk 'vm-a.vhdx'
    $b = New-StDisk 'vm-b.vhdx'
    $q = { param($extra) $h = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }; foreach ($k in $extra.Keys) { $h[$k] = $extra[$k] }; return $h }
    $r1 = Invoke-St 'vm_disk_attach' (& $q @{ path = $a })
    Assert-StOk 'attach the first disk' $r1
    Check 'done' $r1.data.done $true
    $r2 = Invoke-St 'vm_disk_attach' (& $q @{ path = $b })
    Assert-StOk 'attach the second disk' $r2
    $drives = @((Hyper-V\Get-VM -Id $vm.Id).HardDrives | Sort-Object ControllerLocation)
    Check 'two drives' $drives.Count 2
    Check 'the first is on SCSI 0:0' ('' + $drives[0].ControllerType + $drives[0].ControllerNumber + ':' + $drives[0].ControllerLocation) 'SCSI0:0'
    Check 'the second is on SCSI 0:1' ('' + $drives[1].ControllerType + $drives[1].ControllerNumber + ':' + $drives[1].ControllerLocation) 'SCSI0:1'
    Assert-StCode 'the same disk again' (Invoke-St 'vm_disk_attach' (& $q @{ path = $a })) 'vhd_in_use'
    $other = New-StVm 2
    Assert-StCode 'a disk another VM uses' (Invoke-St 'vm_disk_attach' @{ vmId = ([string]$other.Id); vmName = [string]$other.Name; path = $b }) 'vhd_in_use'
    Assert-StCode 'delete an attached disk' (Invoke-St 'vhd_delete' @{ path = $a; _registeredVmIds = $stNoIds }) 'vhd_in_use'
    Check 'it is kept' (Test-Path -LiteralPath $a) $true
    Assert-StCode 'a file that is not a disk' (Invoke-St 'vm_disk_attach' (& $q @{ path = (Get-StPath 'x.txt') })) 'file_type'
    if ($stEdition -ne 'Core') {
        Assert-StCode 'compact an attached disk' (Start-StOp 'vhd_compact' @{ path = $a; mode = 'pretrimmed' }) 'vhd_in_use'
        Assert-StCode 'shrink an attached disk' (Start-StOp 'vhd_shrink' @{ path = $a; sizeMiB = 8 }) 'vhd_in_use'
    }
    $l = Invoke-St 'vhd_list' @{ path = $stRoot }
    Assert-StOk 'list' $l
    $row = @($l.data.items | Where-Object { $_.name -eq 'vm-a.vhdx' })[0]
    Check 'the list says the disk is used by the VM' (@($row.users | Where-Object { $_.kind -eq 'vm' }).Count) 1
    Check 'and not unused' $row.unused $false
    Assert-StCode 'detach a drive that is not there' (Invoke-St 'vm_disk_detach' (& $q @{ controller = 'scsi'; number = 0; location = 9 })) 'not_found'
    $d1 = Invoke-St 'vm_disk_detach' (& $q @{ controller = 'scsi'; number = 0; location = 1 })
    Assert-StOk 'detach the second disk' $d1
    Check 'the file is kept' (Test-Path -LiteralPath $b) $true
    Check 'one drive is left' @((Hyper-V\Get-VM -Id $vm.Id).HardDrives).Count 1
    Assert-StCode 'the boot disk' (Invoke-St 'vm_disk_detach' (& $q @{ controller = 'scsi'; number = 0; location = 0 })) 'boot_disk'
    # running: a SCSI disk is attached and detached without turning the VM off
    Hyper-V\Start-VM -VM $vm
    $r3 = Invoke-St 'vm_disk_attach' (& $q @{ path = $b })
    Assert-StOk 'attach to a running VM' $r3
    Check 'the VM is still running' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
    Assert-StOk 'detach from a running VM' (Invoke-St 'vm_disk_detach' (& $q @{ controller = 'scsi'; number = 0; location = 1 }))
    if ($stEdition -ne 'Core') {
        # P-D1: a disk is made larger under a running VM when it is a .vhdx on a SCSI controller
        $e = Wait-StOp (Start-StOp 'vhd_expand' @{ path = $a; sizeMiB = 128 })
        Write-Host ("    online expand of a .vhdx on SCSI under a running VM ended {0}: {1}" -f [string]$e.state, (ConvertTo-Json -InputObject $e.error -Compress -Depth 4))
        Check 'online expand' ([string]$e.state) 'succeeded'
        Check 'the disk is larger' ([long](Hyper-V\Get-VHD -Path $a).Size) (128MB)
    }
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
}

Case 'a generation 1 VM: IDE when it is off, SCSI when it runs, and no IDE change while it runs' 'real' {
    $vm = New-StVm 1
    $a = New-StDisk 'g1-a.vhd'
    $r = Invoke-St 'vm_disk_attach' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; path = $a }
    Assert-StOk 'attach to an off generation 1 VM' $r
    $d = @((Hyper-V\Get-VM -Id $vm.Id).HardDrives)[0]
    Check 'it is on IDE' ([string]$d.ControllerType) 'IDE'
    Hyper-V\Start-VM -VM $vm
    Assert-StCode 'an IDE drive is not removed while the VM runs' (Invoke-St 'vm_disk_detach' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; controller = 'ide'; number = [int]$d.ControllerNumber; location = [int]$d.ControllerLocation }) 'vm_must_be_off'
    Assert-StCode 'an image that is not there' (Invoke-St 'vm_dvd_set' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; path = (Get-StPath 'g1.iso') }) 'iso_missing'
    [IO.File]::WriteAllBytes((Get-StPath 'g1.iso'), (New-Object byte[] 4096))
    # a generation 1 machine has a DVD drive of its own: an image goes in it while it runs
    Assert-StOk 'an image in the DVD drive of a running generation 1 VM' (Invoke-St 'vm_dvd_set' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; path = (Get-StPath 'g1.iso') })
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
    foreach ($x in @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives)) { Hyper-V\Remove-VMDvdDrive -VMDvdDrive $x }
    Hyper-V\Start-VM -VM $vm
    Assert-StCode 'a DVD drive is not added while the VM runs, generation 1' (Invoke-St 'vm_dvd_set' @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name; path = (Get-StPath 'g1.iso') }) 'vm_must_be_off'
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
}

Case 'a DVD image: set on a VM that has no drive, eject, a file that is not there, and an ISO in a drive is not deleted' 'real' {
    $vm = New-StVm 2
    $iso = Get-StPath 'dvd.iso'
    [IO.File]::WriteAllBytes($iso, (New-Object byte[] 8192))
    $q = @{ vmId = ([string]$vm.Id); vmName = [string]$vm.Name }
    Assert-StCode 'eject with no drive' (Invoke-St 'vm_dvd_set' $q) 'not_found'
    Assert-StCode 'an image that is not there' (Invoke-St 'vm_dvd_set' ($q + @{ path = (Get-StPath 'none.iso') })) 'iso_missing'
    Assert-StCode 'a file that is not an image' (Invoke-St 'vm_dvd_set' ($q + @{ path = (Get-StPath 'old.vhd') })) 'file_type'
    Assert-StOk 'set the image' (Invoke-St 'vm_dvd_set' ($q + @{ path = $iso }))
    $dvd = @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives)
    Check 'one drive with the image' $dvd.Count 1
    Check 'the image' ([string]$dvd[0].Path) $iso
    Assert-StCode 'delete an ISO that a DVD drive holds' (Invoke-St 'vhd_delete' @{ path = $iso; _registeredVmIds = $stNoIds }) 'vhd_in_use'
    Check 'the ISO is kept' (Test-Path -LiteralPath $iso) $true
    $e = Invoke-St 'vm_dvd_set' $q
    Assert-StOk 'eject' $e
    Write-Host ("    eject answered: {0}; the drives now: {1}" -f (ConvertTo-Json -InputObject $e.data -Compress -Depth 4), (ConvertTo-Json -InputObject @((Hyper-V\Get-VM -Id $vm.Id).DVDDrives | ForEach-Object { @{ n = $_.ControllerNumber; l = $_.ControllerLocation; p = $_.Path } }) -Compress))
    # The module in the PowerShell 7 compatibility session can show the old image for a moment; the script itself read the drive again before it answered.
    $until = [datetime]::UtcNow.AddSeconds(15)
    while ([string](@((Hyper-V\Get-VM -Id $vm.Id).DVDDrives)[0]).Path -ne '' -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500 }
    Check 'ejected' ([string](@((Hyper-V\Get-VM -Id $vm.Id).DVDDrives)[0]).Path) ''
    Assert-StOk 'delete the ISO once nothing holds it' (Invoke-St 'vhd_delete' @{ path = $iso; _registeredVmIds = $stNoIds })
    Check 'the ISO is gone' (Test-Path -LiteralPath $iso) $false
}

Case 'list, get and delete: the kinds of file, the unused marker, an .avhdx that is never deleted, and no delete without the VM list' 'real' {
    $loose = New-StDisk 'loose.vhdx'
    [IO.File]::WriteAllBytes((Get-StPath 'notes.txt'), (New-Object byte[] 10))
    [IO.File]::WriteAllBytes((Get-StPath 'ghost.avhdx'), (New-Object byte[] 4096))
    $l = Invoke-St 'vhd_list' @{ path = $stRoot }
    Assert-StOk 'list' $l
    $names = @($l.data.items | ForEach-Object { $_.name })
    Check 'a text file is not listed' ($names -contains 'notes.txt') $false
    Check 'a disk is listed' ($names -contains 'loose.vhdx') $true
    $row = @($l.data.items | Where-Object { $_.name -eq 'loose.vhdx' })[0]
    Check 'a loose disk is unused' $row.unused $true
    Check 'with its type' $row.type 'dynamic'
    $ghost = @($l.data.items | Where-Object { $_.name -eq 'ghost.avhdx' })[0]
    Check 'a damaged file is listed as unreadable' $ghost.readable $false
    Assert-StCode 'an .avhdx is never deleted' (Invoke-St 'vhd_delete' @{ path = (Get-StPath 'ghost.avhdx'); _registeredVmIds = $stNoIds }) 'file_type'
    Check 'it is kept' (Test-Path -LiteralPath (Get-StPath 'ghost.avhdx')) $true
    Assert-StCode 'a delete with no VM list' (Invoke-St 'vhd_delete' @{ path = $loose }) 'command_failed'
    Check 'nothing was deleted' (Test-Path -LiteralPath $loose) $true
    Assert-StCode 'a file that is not there' (Invoke-St 'vhd_delete' @{ path = (Get-StPath 'nope.vhdx'); _registeredVmIds = $stNoIds }) 'not_found'
    Assert-StCode 'a path through a staging folder' (Invoke-St 'vhd_delete' @{ path = (Join-Path (Get-StPath '.easyrmm-partial-abcd1234') 'a.vhdx'); _registeredVmIds = $stNoIds }) 'path_refused'
    $g = Invoke-St 'vhd_get' @{ path = $loose }
    Assert-StOk 'get' $g
    Check 'valid' $g.data.valid $true
    Assert-StCode 'get a file that is not there' (Invoke-St 'vhd_get' @{ path = (Get-StPath 'nope.vhdx') }) 'not_found'
    Assert-StOk 'delete an unattached disk' (Invoke-St 'vhd_delete' @{ path = $loose; _registeredVmIds = $stNoIds })
    Check 'it is gone' (Test-Path -LiteralPath $loose) $false
}

if ($script:HvClean) { Remove-HvRunnerWorld }

# the work folder is removed; a junction is removed itself, never followed
if ($script:HvBackend -eq 'real' -and (Test-Path -LiteralPath $stRoot)) {
    foreach ($j in @(Get-ChildItem -LiteralPath $stRoot -Force | Where-Object { ([int]$_.Attributes -band [int][IO.FileAttributes]::ReparsePoint) -ne 0 })) { cmd.exe /c rmdir "`"$($j.FullName)`"" | Out-Null }
    Start-Sleep -Seconds 2
    Remove-Item -LiteralPath $stRoot -Recurse -Force -ErrorAction SilentlyContinue
}
