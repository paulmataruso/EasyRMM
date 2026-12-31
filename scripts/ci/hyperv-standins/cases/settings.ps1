# Cases for the Hyper-V VM settings scripts (ADR-0099 sections 4 and 5.3, WP-SET): the generated files in
# server/internal/winmod/hyperv/settings/scripts, run with their parameters on standard input through Invoke-HvScript
# (harness.ps1). Dot-sourced by scripts/ci/test-hyperv-helpers.ps1; see harness.ps1 for the case kinds.
#
# A hosted runner has real Hyper-V, so every setting is changed on a real VM that has no operating system and read back with the
# module's own cmdlets. The stand-ins cover only what a runner cannot show: a clustered VM.

$ErrorActionPreference = 'Stop'

function New-StVm([string]$Label, [int]$Generation = 2) {
    return (Hyper-V\New-VM -Name (New-HvName $Label) -Generation $Generation -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder "st-$Label"))
}
function Invoke-St([string]$Action, $Vm, [hashtable]$Extra = @{}) {
    $q = @{ vmId = ([string]$Vm.Id); vmName = [string]$Vm.Name }
    foreach ($k in $Extra.Keys) { $q[$k] = $Extra[$k] }
    return (Invoke-HvScript 'settings' $Action $q)
}
# Hyper-V's reads of a VM can lag a change by a moment on the hosted runner (seen: notes, name and Secure Boot read their old value right
# after an answer of done), so a check reads again until the value is what was asked, for up to 30 seconds, and fails with the last value
# it read. On the stand-in backend the value is read once.
function Check-Settled([string]$Name, [scriptblock]$Read, $Want) {
    $until = [datetime]::UtcNow.AddSeconds($(if ($script:HvBackend -eq 'real') { 30 } else { 0 }))
    $wantJson = ConvertTo-Json -InputObject $Want -Compress -Depth 8
    $got = & $Read
    if ($Want -is [array] -and $got -isnot [array]) { $got = @($got) }
    while ((ConvertTo-Json -InputObject $got -Compress -Depth 8) -ne $wantJson -and [datetime]::UtcNow -lt $until) {
        Start-Sleep -Seconds 1
        $got = & $Read
        if ($Want -is [array] -and $got -isnot [array]) { $got = @($got) }
    }
    Check $Name $got $Want
}
function Get-StVm($Vm) { return (Hyper-V\Get-VM -Id $Vm.Id -ErrorAction Stop) }
# The VM's notes as Hyper-V reports them, read again for up to 20 seconds until they are what was asked: the script's own answer is printed so a
# run's log shows what Hyper-V said when it was asked and what it said later.
function Get-StNotes($Vm, [string]$Want, $R) {
    $until = [datetime]::UtcNow.AddSeconds(20)
    $got = [string](Get-StVm $Vm).Notes
    while ($got -ne $Want -and [datetime]::UtcNow -lt $until) { Start-Sleep -Seconds 1; $got = [string](Get-StVm $Vm).Notes }
    if ($got -ne $Want -and $null -ne $R) { Write-Host ('    the script answered new = ' + [string]$R.data.new + ', old = ' + [string]$R.data.old) }
    return $got
}
function Assert-StOk([string]$Step, $R) {
    if ($R.ok -ne $true) { throw "$Step refused: $($R.error.code): $($R.error.message)" }
    Check "$Step done" $R.data.done $true
    Check-True "$Step carries the VM's row" ($null -ne $R.data.row -and -not [string]::IsNullOrEmpty([string]$R.data.row.id))
    Check-True "$Step carries old and new as text" (($R.data.old -is [string]) -and ($R.data.new -is [string]) -and $R.data.old.Length -gt 0 -and $R.data.new.Length -gt 0)
}
function Assert-StRefused([string]$Step, $R, [string]$Code) {
    Check "$Step code" (Get-HvCode $R) $Code
}
# Hyper-V is the judge of what a running VM may change. A change it does not allow must come back as vm_must_be_off (never a bare
# command_failed); a change it allows is a success. The result is printed so a run's log shows which one Hyper-V chose.
function Get-StLiveOutcome([string]$Step, $R) {
    $code = Get-HvCode $R
    Write-Host ("    {0} while running: {1}" -f $Step, $(if ($code -eq '') { 'allowed' } else { "refused ($code)" }))
    Check-True "$Step is allowed or says vm_must_be_off" ($code -eq '' -or $code -eq 'vm_must_be_off')
    return $code
}

# --- refusals that make no change (both backends)
Case 'a refusal before any change: no VM named, a wildcard, a renamed VM, a name already taken, a request that names no setting' 'real' {
    $vm = New-StVm 'ref'
    $other = New-StVm 'taken'
    Assert-StRefused 'no VM named' (Invoke-HvScript 'settings' 'vm_set_general' '{}') 'invalid_params'
    Assert-StRefused 'a wildcard in the ID' (Invoke-HvScript 'settings' 'vm_set_general' @{ vmId = '*'; vmName = [string]$vm.Name; notes = 'x' }) 'not_found'
    Assert-StRefused 'a renamed VM' (Invoke-HvScript 'settings' 'vm_set_general' @{ vmId = ([string]$vm.Id); vmName = 'another name'; notes = 'x' }) 'vm_renamed'
    Assert-StRefused 'no setting named' (Invoke-St 'vm_set_general' $vm) 'invalid_params'
    Assert-StRefused 'a name taken by another VM' (Invoke-St 'vm_set_general' $vm @{ newName = ([string]$other.Name).ToUpperInvariant() }) 'exists'
    Check-Settled 'the name is unchanged' { [string](Get-StVm $vm).Name } ([string]$vm.Name)
    Assert-StRefused 'a service the VM does not have' (Invoke-St 'vm_integration_set' $vm @{ serviceId = '11111111-2222-3333-4444-555555555555'; enabled = $true }) 'not_found'
    Assert-StRefused 'no service named' (Invoke-St 'vm_integration_set' $vm @{ enabled = $true }) 'invalid_params'
}
Case 'a VM whose creation was interrupted is refused by a settings change' 'real' {
    $vm = New-StVm 'incomplete'
    Hyper-V\Set-VM -VM $vm -Notes 'EasyRMM:creating:abc'
    Assert-StRefused 'general' (Invoke-St 'vm_set_general' $vm @{ notes = 'x' }) 'vm_incomplete'
    Assert-StRefused 'processor' (Invoke-St 'vm_set_processor' $vm @{ count = 2 }) 'vm_incomplete'
    Check-Settled 'the notes are untouched' { [string](Get-StVm $vm).Notes } 'EasyRMM:creating:abc'
}

# --- general
Case 'general: notes, automatic start and stop, checkpoint type and the name, with old and new in the result' 'real' {
    $vm = New-StVm 'general'
    $r = Invoke-St 'vm_set_general' $vm @{ notes = 'the web server'; autoStartAction = 'start'; autoStartDelay = 30; autoStopAction = 'shut_down'; checkpointType = 'standard' }
    Assert-StOk 'general' $r
    $readNow = { Get-StVm $vm }
    Check 'notes' (Get-StNotes $vm 'the web server' $r) 'the web server'
    Check-Settled 'start action' { [string](& $readNow).AutomaticStartAction } 'Start'
    Check-Settled 'start delay' { [int](& $readNow).AutomaticStartDelay } 30
    Check-Settled 'stop action' { [string](& $readNow).AutomaticStopAction } 'ShutDown'
    Check-Settled 'checkpoint type' { [string](& $readNow).CheckpointType } 'Standard'
    $old = ConvertFrom-Json -InputObject $r.data.old
    $new = ConvertFrom-Json -InputObject $r.data.new
    Check 'old notes' ([string]$old.notes) ''
    Check 'new notes' ([string]$new.notes) 'the web server'
    Check 'old checkpoint type' ([string]$old.checkpointType) 'production'
    Check 'new checkpoint type' ([string]$new.checkpointType) 'standard'
    Check 'new autoStopAction' ([string]$new.autoStopAction) 'shut_down'
    $oldName = [string](Get-StVm $vm).Name
    $newName = New-HvName 'renamed'
    $r2 = Invoke-St 'vm_set_general' $vm @{ newName = $newName }
    Assert-StOk 'rename' $r2
    Check-Settled 'the name' { [string](Get-StVm $vm).Name } $newName
    Check 'the row carries the new name' ([string]$r2.data.row.name) $newName
    Check 'old name' ([string](ConvertFrom-Json -InputObject $r2.data.old).name) $oldName
    Assert-StOk 'rename back' (Invoke-HvScript 'settings' 'vm_set_general' @{ vmId = ([string]$vm.Id); vmName = $newName; newName = $oldName })
    Check-Settled 'the name again' { [string](Get-StVm $vm).Name } $oldName
    Assert-StOk 'rename again' (Invoke-HvScript 'settings' 'vm_set_general' @{ vmId = ([string]$vm.Id); vmName = $oldName; newName = $newName })
    Check-Settled 'the name once more' { [string](Get-StVm $vm).Name } $newName
    # an empty note is a note
    Assert-StOk 'notes cleared' (Invoke-HvScript 'settings' 'vm_set_general' @{ vmId = ([string]$vm.Id); vmName = $newName; notes = '' })
    Check 'notes cleared' (Get-StNotes $vm '' $null) ''
}
Case 'general while running: the name and the notes change live; the automatic stop action is Hyper-V''s to refuse' 'real' {
    $vm = New-StVm 'genlive'
    Hyper-V\Start-VM -VM $vm
    $rn = Invoke-St 'vm_set_general' $vm @{ notes = 'live' }
    Assert-StOk 'notes while running' $rn
    Check 'notes' (Get-StNotes $vm 'live' $rn) 'live'
    Assert-StOk 'start action while running' (Invoke-St 'vm_set_general' $vm @{ autoStartAction = 'nothing'; autoStartDelay = 5 })
    $r = Invoke-St 'vm_set_general' $vm @{ autoStopAction = 'turn_off' }
    $null = Get-StLiveOutcome 'automatic stop action' $r
    $newName = New-HvName 'liverenamed'
    Assert-StOk 'rename while running' (Invoke-St 'vm_set_general' $vm @{ newName = $newName })
    Check-Settled 'the VM is still running' { [string](Get-StVm $vm).State } 'Running'
}

# --- processor
Case 'processor: count, reserve, limit, weight and the two flags on a VM that is off' 'real' {
    $vm = New-StVm 'cpu'
    $r = Invoke-St 'vm_set_processor' $vm @{ count = 2; reserve = 10; maximum = 80; weight = 200; compatibility = $true }
    Assert-StOk 'processor' $r
    $readX = { Hyper-V\Get-VMProcessor -VM $vm }
    Check-Settled 'count' { [int](& $readX).Count } 2
    Check-Settled 'reserve' { [int](& $readX).Reserve } 10
    Check-Settled 'maximum' { [int](& $readX).Maximum } 80
    Check-Settled 'weight' { [int](& $readX).RelativeWeight } 200
    Check-Settled 'compatibility' { [bool](& $readX).CompatibilityForMigrationEnabled } $true
    Check 'old count' ([int](ConvertFrom-Json -InputObject $r.data.old).count) 1
    Check 'new count' ([int](ConvertFrom-Json -InputObject $r.data.new).count) 2
    Check 'the row carries the count' ([int]$r.data.row.cpuCount) 2
}
Case 'processor while running: the weight changes live; the count is Hyper-V''s to refuse' 'real' {
    $vm = New-StVm 'cpulive'
    Hyper-V\Start-VM -VM $vm
    Assert-StOk 'weight while running' (Invoke-St 'vm_set_processor' $vm @{ weight = 300; reserve = 5 })
    Check-Settled 'weight' { [int](Hyper-V\Get-VMProcessor -VM $vm).RelativeWeight } 300
    $r = Invoke-St 'vm_set_processor' $vm @{ count = 2 }
    $code = Get-StLiveOutcome 'processor count' $r
    if ($code -eq 'vm_must_be_off') { Check 'the count is unchanged' ([int](Hyper-V\Get-VMProcessor -VM $vm).Count) 1 }
    $r = Invoke-St 'vm_set_processor' $vm @{ compatibility = $true }
    $null = Get-StLiveOutcome 'migration compatibility' $r
}

# --- memory
Case 'memory: static startup, then dynamic memory with its range and weight' 'real' {
    $vm = New-StVm 'mem'
    $r = Invoke-St 'vm_set_memory' $vm @{ startupMb = 128 }
    Assert-StOk 'static startup' $r
    Check-Settled 'startup' { [long](Hyper-V\Get-VMMemory -VM $vm).Startup } (128MB)
    Check 'old startup' ([long](ConvertFrom-Json -InputObject $r.data.old).startupMb) 64
    Check 'new startup' ([long](ConvertFrom-Json -InputObject $r.data.new).startupMb) 128
    $r = Invoke-St 'vm_set_memory' $vm @{ dynamic = $true; startupMb = 256; minimumMb = 128; maximumMb = 1024; buffer = 25; priority = 70 }
    Assert-StOk 'dynamic' $r
    $readX = { Hyper-V\Get-VMMemory -VM $vm }
    Check-Settled 'dynamic' { [bool](& $readX).DynamicMemoryEnabled } $true
    Check-Settled 'startup' { [long](& $readX).Startup } (256MB)
    Check-Settled 'minimum' { [long](& $readX).Minimum } (128MB)
    Check-Settled 'maximum' { [long](& $readX).Maximum } (1024MB)
    Check-Settled 'buffer' { [int](& $readX).Buffer } 25
    Check-Settled 'priority' { [int](& $readX).Priority } 70
    Check 'the row says dynamic' ([bool]$r.data.row.dynamicMemory) $true
}
Case 'memory rules: the whole set is checked against what the VM has, and nothing changes on a refusal' 'real' {
    $vm = New-StVm 'memrule'
    $r = Invoke-St 'vm_set_memory' $vm @{ dynamic = $true; startupMb = 256; minimumMb = 128; maximumMb = 1024 }
    Assert-StOk 'dynamic range' $r
    # only the startup is named, and it falls under the VM's own minimum
    Assert-StRefused 'startup under the minimum' (Invoke-St 'vm_set_memory' $vm @{ startupMb = 64 }) 'memory_rule'
    # only the maximum is named, and it falls under the VM's own startup
    Assert-StRefused 'maximum under the startup' (Invoke-St 'vm_set_memory' $vm @{ maximumMb = 128 }) 'memory_rule'
    # only the minimum is named, above the VM's own startup
    Assert-StRefused 'minimum over the startup' (Invoke-St 'vm_set_memory' $vm @{ minimumMb = 512 }) 'memory_rule'
    Assert-StRefused 'a size that is not a multiple of 2 MiB' (Invoke-St 'vm_set_memory' $vm @{ startupMb = 257 }) 'memory_rule'
    $readX = { Hyper-V\Get-VMMemory -VM $vm }
    Check-Settled 'startup unchanged' { [long](& $readX).Startup } (256MB)
    Check-Settled 'minimum unchanged' { [long](& $readX).Minimum } (128MB)
    Check-Settled 'maximum unchanged' { [long](& $readX).Maximum } (1024MB)
}
Case 'memory while running: the dynamic range and buffer change live; switching dynamic memory is Hyper-V''s to refuse' 'real' {
    $vm = New-StVm 'memlive'
    Assert-StOk 'dynamic' (Invoke-St 'vm_set_memory' $vm @{ dynamic = $true; startupMb = 128; minimumMb = 64; maximumMb = 512 })
    Hyper-V\Start-VM -VM $vm
    $r = Invoke-St 'vm_set_memory' $vm @{ buffer = 30; priority = 60 }
    $null = Get-StLiveOutcome 'dynamic buffer and priority' $r
    $r = Invoke-St 'vm_set_memory' $vm @{ maximumMb = 1024 }
    $null = Get-StLiveOutcome 'a higher maximum' $r
    $r = Invoke-St 'vm_set_memory' $vm @{ dynamic = $false }
    $code = Get-StLiveOutcome 'dynamic memory off' $r
    if ($code -eq 'vm_must_be_off') { Check 'still dynamic' ([bool](Hyper-V\Get-VMMemory -VM $vm).DynamicMemoryEnabled) $true }
}

# --- firmware
Case 'firmware: Secure Boot off and on, the template, and the boot order, on a generation 2 VM' 'real' {
    $vm = New-StVm 'fw'
    $r = Invoke-St 'vm_set_firmware' $vm @{ secureBoot = $false }
    Assert-StOk 'secure boot off' $r
    Check-Settled 'secure boot' { [string](Hyper-V\Get-VMFirmware -VM $vm).SecureBoot } 'Off'
    Check 'old' ([bool](ConvertFrom-Json -InputObject $r.data.old).secureBoot) $true
    Check 'new' ([bool](ConvertFrom-Json -InputObject $r.data.new).secureBoot) $false
    Assert-StOk 'secure boot on with a template' (Invoke-St 'vm_set_firmware' $vm @{ secureBoot = $true; template = 'MicrosoftUEFICertificateAuthority' })
    $readFw = { Hyper-V\Get-VMFirmware -VM $vm }
    Check-Settled 'secure boot' { [string](& $readFw).SecureBoot } 'On'
    Check-Settled 'template' { [string](& $readFw).SecureBootTemplate } 'MicrosoftUEFICertificateAuthority'
    Hyper-V\Add-VMDvdDrive -VM $vm
    $before = @((Hyper-V\Get-VMFirmware -VM $vm).BootOrder)
    Write-Host ('    boot entries: ' + $before.Count)
    Check-True 'there are two boot entries to put in order' ($before.Count -ge 2)
    $order = ((($before.Count - 1)..0) -join ',')
    $r = Invoke-St 'vm_set_firmware' $vm @{ bootOrder = $order }
    Assert-StOk 'boot order reversed' $r
    Check-Settled 'the first is now the last' { $a = @((Hyper-V\Get-VMFirmware -VM $vm).BootOrder); [string]$a[0].BootType } ([string]$before[$before.Count - 1].BootType)
    Check-Settled 'the last is now the first' { $a = @((Hyper-V\Get-VMFirmware -VM $vm).BootOrder); [string]$a[$a.Count - 1].BootType } ([string]$before[0].BootType)
    Assert-StRefused 'an order that repeats an entry' (Invoke-St 'vm_set_firmware' $vm @{ bootOrder = '0,0' }) 'invalid_params'
    Assert-StRefused 'an order that skips an entry' (Invoke-St 'vm_set_firmware' $vm @{ bootOrder = '0' }) 'invalid_params'
    Assert-StRefused 'an order past the end' (Invoke-St 'vm_set_firmware' $vm @{ bootOrder = '0,9' }) 'invalid_params'
}
Case 'firmware: a generation 1 VM has a start-up order and no Secure Boot' 'real' {
    $vm = New-StVm 'fw1' 1
    Assert-StRefused 'secure boot on generation 1' (Invoke-St 'vm_set_firmware' $vm @{ secureBoot = $false }) 'not_supported'
    Assert-StRefused 'template on generation 1' (Invoke-St 'vm_set_firmware' $vm @{ template = 'MicrosoftWindows' }) 'not_supported'
    $before = @((Hyper-V\Get-VMBios -VM $vm).StartupOrder | ForEach-Object { [string]$_ })
    $order = ((($before.Count - 1)..0) -join ',')
    Assert-StOk 'start-up order reversed' (Invoke-St 'vm_set_firmware' $vm @{ bootOrder = $order })
    Check-Settled 'the order is reversed' { @((Hyper-V\Get-VMBios -VM $vm).StartupOrder | ForEach-Object { [string]$_ }) } @($before[($before.Count - 1)..0])
}
Case 'firmware while running: Secure Boot is Hyper-V''s to refuse' 'real' {
    $vm = New-StVm 'fwlive'
    Hyper-V\Start-VM -VM $vm
    $r = Invoke-St 'vm_set_firmware' $vm @{ secureBoot = $false }
    $code = Get-StLiveOutcome 'secure boot' $r
    if ($code -eq 'vm_must_be_off') { Check 'secure boot unchanged' ([string](Hyper-V\Get-VMFirmware -VM $vm).SecureBoot) 'On' }
}

# --- TPM
Case 'tpm: turn on (the key protector once), again with no change, turn off; not for generation 1 or a VM that runs' 'real' {
    $vm = New-StVm 'tpm'
    $r = Invoke-St 'vm_tpm_enable' $vm
    Assert-StOk 'tpm on' $r
    Check-Settled 'the TPM is on' { [bool](Hyper-V\Get-VMSecurity -VM $vm).TpmEnabled } $true
    Check 'old' ([bool](ConvertFrom-Json -InputObject $r.data.old).tpm) $false
    Check 'new' ([bool](ConvertFrom-Json -InputObject $r.data.new).tpm) $true
    $r = Invoke-St 'vm_tpm_enable' $vm
    Assert-StOk 'tpm on again' $r
    Check 'nothing changed' $r.data.new $r.data.old
    Hyper-V\Start-VM -VM $vm
    Assert-StRefused 'tpm off while running' (Invoke-St 'vm_tpm_disable' $vm) 'vm_must_be_off'
    Hyper-V\Stop-VM -VM $vm -TurnOff -Force
    Assert-StOk 'tpm off' (Invoke-St 'vm_tpm_disable' $vm)
    Check-Settled 'the TPM is off' { [bool](Hyper-V\Get-VMSecurity -VM $vm).TpmEnabled } $false
    Hyper-V\Start-VM -VM $vm
    Assert-StRefused 'tpm on while running' (Invoke-St 'vm_tpm_enable' $vm) 'vm_must_be_off'
    $g1 = New-StVm 'tpm1' 1
    Assert-StRefused 'tpm on, generation 1' (Invoke-St 'vm_tpm_enable' $g1) 'not_supported'
    Assert-StRefused 'tpm off, generation 1' (Invoke-St 'vm_tpm_disable' $g1) 'not_supported'
}

# --- configuration version
Case 'upgrade version: an old VM goes to the newest version; a VM at the newest, with checkpoints, or running is refused' 'real' {
    $versions = @(Hyper-V\Get-VMHostSupportedVersion | ForEach-Object { [string]$_.Version } | Sort-Object { [version]$_ })
    Write-Host ('    supported versions: ' + ($versions -join ', '))
    $newest = $versions[$versions.Count - 1]
    $vm = Hyper-V\New-VM -Name (New-HvName 'ver') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'st-ver') -Version $newest
    Assert-StRefused 'a VM at the newest version' (Invoke-St 'vm_upgrade_version' $vm) 'already_latest'
    if ($versions.Count -lt 2) { Write-Host '    only one configuration version is supported here; the upgrade itself is not run'; return }
    $old = Hyper-V\New-VM -Name (New-HvName 'verold') -Generation 2 -MemoryStartupBytes 64MB -NoVHD -Path (New-HvFolder 'st-verold') -Version $versions[0]
    Check 'the VM is at the old version' ([string]$old.Version) $versions[0]
    Hyper-V\Start-VM -VM $old
    Assert-StRefused 'upgrade while running' (Invoke-St 'vm_upgrade_version' $old) 'vm_must_be_off'
    Hyper-V\Stop-VM -VM $old -TurnOff -Force
    Hyper-V\Checkpoint-VM -VM $old -SnapshotName 'st-before'
    Assert-StRefused 'upgrade with a checkpoint' (Invoke-St 'vm_upgrade_version' $old) 'has_checkpoints'
    Get-StVm $old | Hyper-V\Get-VMSnapshot | Hyper-V\Remove-VMSnapshot
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while (@(Hyper-V\Get-VMSnapshot -VM $old -ErrorAction SilentlyContinue).Count -gt 0 -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 2 }
    $r = Invoke-St 'vm_upgrade_version' $old
    Assert-StOk 'upgrade' $r
    Check-Settled 'the VM is at the newest version' { [string](Get-StVm $old).Version } $newest
    Check 'old version' ([string](ConvertFrom-Json -InputObject $r.data.old).version) $versions[0]
    Check 'new version' ([string](ConvertFrom-Json -InputObject $r.data.new).version) $newest
}

# --- integration services
Case 'integration services: one is turned off and on by its GUID, on a VM that is off and on one that runs' 'real' {
    $vm = New-StVm 'svc'
    $timeSync = '2497f4de-e9fa-4204-80e4-4b75c46419c0'
    $find = { (Hyper-V\Get-VMIntegrationService -VM (Get-StVm $vm) | Where-Object { ([string]$_.Id).Split('\')[-1].ToLowerInvariant() -eq $timeSync }) }
    Check-Settled 'the GUID names Time Synchronization' { @(& $find).Count } 1
    Check-Settled 'it starts on' { [bool](& $find).Enabled } $true
    $r = Invoke-St 'vm_integration_set' $vm @{ serviceId = $timeSync.ToUpperInvariant(); enabled = $false }
    Assert-StOk 'time sync off' $r
    Check-Settled 'it is off' { [bool](& $find).Enabled } $false
    Check 'old' ([bool](ConvertFrom-Json -InputObject $r.data.old).enabled) $true
    Check 'new' ([bool](ConvertFrom-Json -InputObject $r.data.new).enabled) $false
    Check-Settled 'the others are untouched (Guest Service Interface starts off)' { @(Hyper-V\Get-VMIntegrationService -VM (Get-StVm $vm) | Where-Object { $_.Enabled -ne $true }).Count } 2
    Hyper-V\Start-VM -VM $vm
    Assert-StOk 'time sync on while running' (Invoke-St 'vm_integration_set' $vm @{ serviceId = $timeSync; enabled = $true })
    Check-Settled 'it is on' { [bool](& $find).Enabled } $true
}

# --- metering
Case 'metering: on, reset, off; reset needs it on' 'real' {
    $vm = New-StVm 'meter'
    Check-Settled 'it starts off' { [bool](Get-StVm $vm).ResourceMeteringEnabled } $false
    Assert-StRefused 'reset while off' (Invoke-St 'vm_metering_set' $vm @{ mode = 'reset' }) 'metering_off'
    $r = Invoke-St 'vm_metering_set' $vm @{ mode = 'enable' }
    Assert-StOk 'enable' $r
    Check-Settled 'it is on' { [bool](Get-StVm $vm).ResourceMeteringEnabled } $true
    Check 'old' ([bool](ConvertFrom-Json -InputObject $r.data.old).metering) $false
    Check 'new' ([bool](ConvertFrom-Json -InputObject $r.data.new).metering) $true
    Hyper-V\Start-VM -VM $vm
    Assert-StOk 'reset while running' (Invoke-St 'vm_metering_set' $vm @{ mode = 'reset' })
    Check-Settled 'still on' { [bool](Get-StVm $vm).ResourceMeteringEnabled } $true
    Assert-StOk 'disable while running' (Invoke-St 'vm_metering_set' $vm @{ mode = 'disable' })
    Check-Settled 'it is off' { [bool](Get-StVm $vm).ResourceMeteringEnabled } $false
}

# --- a clustered VM is refused by every action, with no change
Case 'a clustered VM is refused by every settings script and nothing changes' 'standin' {
    $vm = New-StVm 'cl'
    $vm.IsClustered = $true
    $extra = @{
        vm_set_general = @{ notes = 'x' }; vm_set_processor = @{ count = 2 }; vm_set_memory = @{ startupMb = 128 }; vm_set_firmware = @{ secureBoot = $false }
        vm_tpm_enable = @{}; vm_tpm_disable = @{}; vm_upgrade_version = @{}
        vm_integration_set = @{ serviceId = '2497f4de-e9fa-4204-80e4-4b75c46419c0'; enabled = $false }; vm_metering_set = @{ mode = 'enable' }
    }
    foreach ($a in $extra.Keys) { Assert-StRefused $a (Invoke-St $a $vm $extra[$a]) 'clustered_vm' }
    Check-Settled 'the VM is still off' { [string](Get-StVm $vm).State } 'Off'
}
