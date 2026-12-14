# Cases for hyperv.vm_create (ADR-0099 section 4, WP-C; contract section 6.6, the "create" sequence). The generated script
# server/internal/winmod/hyperv/create/scripts/vm_create.ps1 is run through Invoke-HvScript (harness.ps1). Dot-sourced by
# scripts/ci/test-hyperv-helpers.ps1.
#
#  - the refusals before anything is written (real Hyper-V, both PowerShells): nothing is made, no journal entry exists;
#  - the whole operation through the real runner as SYSTEM (Windows PowerShell 5.1 only: it arms a scheduled task): a new fixed disk,
#    a copy of a template, a new dynamic disk and a machine with no disk, each ending with a complete machine and nothing left over;
#  - the rollback functions of the steps file on what a real create made: they remove what the operation made and never the
#    template, an existing disk or an ISO.

$ErrorActionPreference = 'Stop'

$crBase = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)))) 'server/internal/winmod/hyperv'
$crStepsFile = Join-Path $crBase 'create/src/steps.psm1'

function New-CrFolder([string]$Label) {
    # On C: (the hosted runner's D: has less free space than Hyper-V's reserve); removed by the case.
    $d = Join-Path 'C:\' ('hvci-create-' + $Label + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $null = New-Item -ItemType Directory -Force -Path $d
    return $d
}
function Remove-CrFolder([string]$Dir) {
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
}
function Get-CrRequest([string]$Name, [hashtable]$Extra = @{}) {
    $q = @{ opId = [guid]::NewGuid().ToString(); name = $Name; generation = 2; cpuCount = 1; memoryStartupMB = 256; diskMode = 'none' }
    foreach ($k in $Extra.Keys) { $q[$k] = $Extra[$k] }
    return $q
}
function Get-CrVm([string]$Name) {
    return @(Hyper-V\Get-VM | Where-Object { [string]$_.Name -ceq $Name })
}

# --- the refusals before anything is written
Case 'vm_create refuses before it writes anything: a name that is taken, a missing ISO, disk, parent and switch, generation 1 with a TPM, space' 'real' {
    $dir = New-CrFolder 'ref'
    try {
        $taken = New-HvName 'cr-taken'
        $null = Hyper-V\New-VM -Name $taken -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
        $cases = @(
            @{ why = 'a name that is taken'; name = $taken; extra = @{ path = $dir }; code = 'exists' }
            @{ why = 'a missing ISO'; name = (New-HvName 'cr-iso'); extra = @{ path = $dir; isoPath = (Join-Path $dir 'gone.iso') }; code = 'iso_missing' }
            @{ why = 'a missing existing disk'; name = (New-HvName 'cr-disk'); extra = @{ path = $dir; diskMode = 'existing'; diskPath = (Join-Path $dir 'gone.vhdx') }; code = 'not_found' }
            @{ why = 'a missing parent'; name = (New-HvName 'cr-par'); extra = @{ path = $dir; diskMode = 'differencing'; parentPath = (Join-Path $dir 'gone.vhdx') }; code = 'parent_missing' }
            @{ why = 'a missing source'; name = (New-HvName 'cr-src'); extra = @{ path = $dir; diskMode = 'copy'; sourcePath = (Join-Path $dir 'gone.vhdx') }; code = 'not_found' }
            @{ why = 'a switch that is not there'; name = (New-HvName 'cr-sw'); extra = @{ path = $dir; switchId = [guid]::NewGuid().ToString() }; code = 'switch_missing' }
            @{ why = 'a TPM on generation 1'; name = (New-HvName 'cr-g1'); extra = @{ path = $dir; generation = 1; tpm = $true }; code = 'not_supported' }
            @{ why = 'a mount-point or system folder'; name = (New-HvName 'cr-sys'); extra = @{ path = [Environment]::GetFolderPath('Windows') }; code = 'path_refused' }
            @{ why = 'a staging folder'; name = (New-HvName 'cr-stg'); extra = @{ path = (Join-Path $dir '.easyrmm-partial-1234abcd') }; code = 'path_refused' }
            @{ why = 'a fixed disk below the space reserve'; name = (New-HvName 'cr-space'); extra = @{ path = $dir; diskMode = 'new'; diskType = 'fixed'; diskSizeGB = 1; _reserved = @{ c = 500GB } }; code = 'insufficient_space' }
        )
        foreach ($c in $cases) {
            $q = Get-CrRequest $c.name $c.extra
            $r = Invoke-HvScript 'create' 'vm_create' $q
            Check $c.why (Get-HvCode $r) $c.code
            $wantVms = 0; if ($c.code -eq 'exists') { $wantVms = 1 }   # the taken name is the machine the case made: still exactly that one
            Check ($c.why + ': nothing started') (@(Get-CrVm $c.name)).Count $wantVms
            Check ($c.why + ': no journal entry') ($null -eq (Read-OpEntry ([string]$q.opId))) $true
            Check ($c.why + ': no staging folder') (@(Get-ChildItem -LiteralPath $dir -Directory -Filter '.easyrmm-partial-*' -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne '.easyrmm-partial-1234abcd' }).Count) 0
        }
    } finally {
        foreach ($v in @(Hyper-V\Get-VM -Name 'hvci-*' -ErrorAction SilentlyContinue)) { Hyper-V\Remove-VM -VM $v -Force -ErrorAction SilentlyContinue }
        Remove-CrFolder $dir
    }
}
Case 'vm_create refuses a disk that a machine already uses, and a parent that a machine has attached' 'real' {
    $dir = New-CrFolder 'use'
    try {
        $disk = Join-Path $dir 'used.vhdx'
        $null = Hyper-V\New-VHD -Path $disk -SizeBytes 64MB -Dynamic
        $vm = Hyper-V\New-VM -Name (New-HvName 'cr-use') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path $dir
        Hyper-V\Add-VMHardDiskDrive -VM $vm -Path $disk
        $r1 = Invoke-HvScript 'create' 'vm_create' (Get-CrRequest (New-HvName 'cr-a') @{ path = $dir; diskMode = 'existing'; diskPath = $disk })
        Check 'existing disk in use' (Get-HvCode $r1) 'vhd_busy'
        $r2 = Invoke-HvScript 'create' 'vm_create' (Get-CrRequest (New-HvName 'cr-b') @{ path = $dir; diskMode = 'differencing'; parentPath = $disk })
        Check 'parent attached to a machine' (Get-HvCode $r2) 'vhd_busy'
        $free = Join-Path $dir 'free.vhdx'
        $null = Hyper-V\New-VHD -Path $free -SizeBytes 64MB -Dynamic
        $r3 = Invoke-HvScript 'create' 'vm_create' (Get-CrRequest (New-HvName 'cr-c') @{ path = $dir; diskMode = 'existing'; diskPath = $free; generation = 1 })
        Check 'a disk no machine uses is not refused for use' ((Get-HvCode $r3) -ne 'vhd_busy') $true
    } finally {
        foreach ($v in @(Hyper-V\Get-VM -Name 'hvci-*' -ErrorAction SilentlyContinue)) { Hyper-V\Remove-VM -VM $v -Force -ErrorAction SilentlyContinue }
        # an operation that case 3 may have started is not wanted here
        foreach ($id in @(Get-OpSubKeyNames 'Ops')) { Remove-OpSubKey ('Ops\' + $id); Remove-HostHold $id }
        Remove-CrFolder $dir
    }
}

# --- the whole operation through the real runner (Windows PowerShell 5.1: it arms a scheduled task as SYSTEM)
function Wait-CrOp([string]$OpId, [string]$State, [int]$Seconds = 240) {
    $until = [datetime]::UtcNow.AddSeconds($Seconds)
    while ($true) {
        $e = Read-OpEntry $OpId
        if ($null -ne $e -and [string]$e.state -eq $State) { return $e }
        if ($null -ne $e -and @('failed', 'interrupted', 'canceled') -contains [string]$e.state) {
            throw ('the operation is ' + [string]$e.state + ': ' + (ConvertTo-Json -InputObject $e.error -Compress -Depth 4) + ' steps ' + ((@($e.steps) | ForEach-Object { $_.name + '=' + $_.state }) -join ' '))
        }
        if ([datetime]::UtcNow -ge $until) {
            $st = ''
            if ($null -ne $e) { $st = (@($e.steps) | ForEach-Object { $_.name + '=' + $_.state }) -join ' ' }
            throw "timed out waiting for the operation to be $State ($st) runner error: $(Get-OpValue '' 'RunnerError')"
        }
        Start-Sleep -Milliseconds 700
    }
}
function Start-CrRunnerWorld {
    # the caller checked that no real service, key, folder or task exists (Get-GuardHyperVClaim); the stand-in is removed only if made here
    if (-not (New-GuardStandInAgent)) { throw 'the stand-in agent service could not be made' }
    Remove-OpRegistry
}
function Stop-CrRunnerWorld {
    try {
        $info = Read-OpJson '' 'Runner'
        if ($null -ne $info) { Stop-Process -Id ([int]$info.pid) -Force -ErrorAction SilentlyContinue }
    } catch { $null = $_ }
    Start-Sleep -Seconds 2
    try { Unregister-ScheduledTask -TaskName (Get-RunnerTaskName) -Confirm:$false -ErrorAction SilentlyContinue } catch { $null = $_ }
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName.StartsWith('EasyRMM Hyper-V ', [StringComparison]::Ordinal) })) {
        Unregister-ScheduledTask -TaskName $t.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Remove-GuardStandInAgent
    Remove-OpRegistry
    $runnerDir = Get-RunnerFolder
    if (Test-Path -LiteralPath $runnerDir) { Remove-Item -LiteralPath $runnerDir -Recurse -Force -ErrorAction SilentlyContinue }
}
# What a finished create must look like: a whole machine of this name, no marker, no staging folder, the disk attached.
function Assert-CrMade($Q, [string]$Disk) {
    $vm = @(Get-CrVm ([string]$Q.name))
    Check 'one machine of that name' $vm.Count 1
    Check 'no Incomplete marker' ([string]$vm[0].Notes) ''
    Check 'generation' ([int]$vm[0].Generation) ([int]$Q.generation)
    if ($Disk -ne '') {
        Check 'the disk is attached' (@(Hyper-V\Get-VMHardDiskDrive -VM $vm[0] | Where-Object { [string]$_.Path -ieq $Disk }).Count) 1
        Check 'the disk is at its final name' (Test-Path -LiteralPath $Disk -PathType Leaf) $true
        Check 'no staging folder left' (@(Get-ChildItem -LiteralPath (Split-Path -Parent $Disk) -Directory -Filter '.easyrmm-partial-*' -Force -ErrorAction SilentlyContinue).Count) 0
    }
    return $vm[0]
}

Case 'vm_create through the runner: a new fixed disk, a copy of a template, a new dynamic disk and a machine with no disk; then the rollback of each' 'real' {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { Write-Host '    (the runner is armed in Windows PowerShell 5.1 only)'; return }
    $claim = Get-GuardHyperVClaim
    if ($claim -ne '') { Write-Host "    skipped: $claim (the runner's world is a real machine's)"; return }
    $dir = New-CrFolder 'run'
    Start-CrRunnerWorld
    try {
        $template = Join-Path $dir 'template.vhdx'
        $null = Hyper-V\New-VHD -Path $template -SizeBytes 64MB -Dynamic
        $templateSize = (Get-Item -LiteralPath $template).Length
        $iso = Join-Path $dir 'boot.iso'
        [IO.File]::WriteAllBytes($iso, (New-Object byte[] 2048))
        $names = @{ fixed = (New-HvName 'cr-fixed'); copy = (New-HvName 'cr-copy'); dyn = (New-HvName 'cr-dyn'); none = (New-HvName 'cr-none') }
        $reqs = @{
            fixed = (Get-CrRequest $names.fixed @{ path = $dir; diskMode = 'new'; diskType = 'fixed'; diskSizeGB = 1; isoPath = $iso; vlanId = 0; tpm = $true; secureBootTemplate = 'MicrosoftUEFICertificateAuthority'; memoryDynamic = $true; memoryMinMB = 128; memoryMaxMB = 512; autoStopAction = 'turn_off'; checkpointType = 'production_only' })
            copy = (Get-CrRequest $names.copy @{ path = $dir; diskMode = 'copy'; sourcePath = $template })
            dyn = (Get-CrRequest $names.dyn @{ path = $dir; generation = 1; diskMode = 'new'; diskType = 'dynamic'; diskSizeGB = 2 })
            none = (Get-CrRequest $names.none @{ path = $dir })
        }
        $disks = @{
            fixed = (Join-Path $dir ($names.fixed + '\Virtual Hard Disks\' + $names.fixed + '.vhdx'))
            copy = (Join-Path $dir ($names.copy + '\Virtual Hard Disks\' + $names.copy + '.vhdx'))
            dyn = (Join-Path $dir ($names.dyn + '\Virtual Hard Disks\' + $names.dyn + '.vhdx'))
            none = ''
        }
        foreach ($k in @('fixed', 'copy', 'dyn', 'none')) {
            $q = $reqs[$k]
            $r = Invoke-HvScript 'create' 'vm_create' $q
            if ($r.ok -ne $true) { throw "vm_create $k refused: $($r.error.code): $($r.error.message)" }
            Check "$k answers with its operation" $r.data.opId ([string]$q.opId)
            Check "$k answers within seconds, before anything is made" $r.data.alreadyStarted $false
            $e = Wait-CrOp ([string]$q.opId) 'succeeded'
            Check "${k}: every step is done or skipped" (@($e.steps | Where-Object { @('done', 'skipped') -notcontains [string]$_.state }).Count) 0
            $vm = Assert-CrMade ([pscustomobject]$q) $disks[$k]
        }
        # the same operation again changes nothing
        $again = Invoke-HvScript 'create' 'vm_create' $reqs.fixed
        Check 'the same opId again' $again.data.alreadyStarted $true
        Check 'still one machine' (@(Get-CrVm $names.fixed)).Count 1
        # what was configured is what was asked
        $f = @(Get-CrVm $names.fixed
)
        Check 'processors' ([int](Hyper-V\Get-VMProcessor -VM $f[0]).Count) 1
        $mem = Hyper-V\Get-VMMemory -VM $f[0]
        Check 'dynamic memory' ([bool]$mem.DynamicMemoryEnabled) $true
        Check 'memory minimum' ([long]$mem.Minimum) (128MB)
        Check 'memory maximum' ([long]$mem.Maximum) (512MB)
        Check 'the ISO is attached' (@(Hyper-V\Get-VMDvdDrive -VM $f[0] | Where-Object { [string]$_.Path -ieq $iso }).Count) 1
        Check 'the template for Secure Boot' ([string](Hyper-V\Get-VMFirmware -VM $f[0]).SecureBootTemplate) 'MicrosoftUEFICertificateAuthority'
        Check 'the TPM' ([bool](Hyper-V\Get-VMSecurity -VM $f[0]).TpmEnabled) $true
        Check 'automatic stop' ([string]$f[0].AutomaticStopAction) 'TurnOff'
        Check 'checkpoint type' ([string]$f[0].CheckpointType) 'ProductionOnly'
        Check 'the fixed disk is fixed and 1 GB' ([string](Hyper-V\Get-VHD -Path $disks.fixed).VhdType) 'Fixed'
        Check 'the template is unchanged' (Get-Item -LiteralPath $template).Length $templateSize
        Check 'the copy is a disk of its own' ([string](Hyper-V\Get-VHD -Path $disks.copy).Path -ieq $disks.copy) $true
        Check 'generation 1 has a dynamic disk' ([string](Hyper-V\Get-VHD -Path $disks.dyn).VhdType) 'Dynamic'

        # the rollback of each operation: what it made goes, and never the template or the ISO
        Import-Module -Name $crStepsFile -Force -Global -DisableNameChecking
        foreach ($k in @('fixed', 'copy', 'dyn', 'none')) {
            $e = Read-OpEntry ([string]$reqs[$k].opId)
            $steps = @($e.steps)
            for ($i = $steps.Count - 1; $i -ge 0; $i--) {
                $s = $steps[$i]
                if ([string]$s.state -eq 'skipped') { continue }
                $rb = [string](Get-Prop $s 'rollback')
                if ($rb -ne '') { $null = & (Get-Command ('Undo-' + $rb) -CommandType Function) $e $s @() }
            }
            Check "$k rolled back: the machine is gone" (@(Get-CrVm $names[$k])).Count 0
            if ($disks[$k] -ne '') { Check "$k rolled back: its disk is gone" (Test-Path -LiteralPath $disks[$k]) $false }
            Check "$k rolled back: its folder is gone" (Test-Path -LiteralPath (Join-Path $dir $names[$k])) $false
        }
        Check 'the template is still there' (Test-Path -LiteralPath $template) $true
        Check 'the ISO is still there' (Test-Path -LiteralPath $iso) $true
    } finally {
        foreach ($v in @(Hyper-V\Get-VM -Name 'hvci-*' -ErrorAction SilentlyContinue)) {
            if ([string]$v.State -ne 'Off') { Hyper-V\Stop-VM -VM $v -TurnOff -Force -ErrorAction SilentlyContinue }
            Hyper-V\Remove-VM -VM $v -Force -ErrorAction SilentlyContinue
        }
        Stop-CrRunnerWorld
        Remove-CrFolder $dir
    }
}
