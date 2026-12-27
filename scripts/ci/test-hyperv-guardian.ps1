# Proves the Hyper-V guardian package (ADR-0115 section 8, work packages W3-6a and W3-6b) on a Windows computer with real Hyper-V and its Host
# Guardian client: the TPM read of a VM, the host's guardians, the export of a guardian's public part, and the per-VM grant through the real
# runner, its refusals, its Roll back (the old key protector back byte for byte) and the Roll back it refuses once the VM has run
# (protector_changed); then the guardian copy, a round trip between two guardians on this one host: sent, its keys taken away, received and
# imported not exportable, the one-time key gone, a tampered envelope refused, guardian_in_use, and a canceled receive that leaves nothing. It
# runs the generated scripts of server/internal/winmod/hyperv/guardian/scripts as the agent would.
#
# The other host is a stand-in: a guardian made here with New-HgsGuardian, exported (its public part, as the server reads it on that host),
# then removed with its certificates, so that, like another host's, none of its keys is on this computer.
#
# A key protector names its guardians by their certificates only: the owner and the guardians of vm_tpm_status have no name, and are matched
# with the host's guardians by their thumbprints.
#
# Windows PowerShell 5.1, elevated, on a throwaway computer (the hosted runner): it creates VMs named hvci-*, guardians named hvci-* and
# "EasyRMM hvci-*" with their certificates, the host's own guardian when it has none, a scheduled task, a folder in Program Files, a registry key
# under HKLM\SOFTWARE\EasyRMM\HyperV and a service named EasyRMMAgent that never starts, and removes them.
#
#   powershell -File scripts/ci/test-hyperv-guardian.ps1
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
if (-not (Get-Command -Module HgsClient -Name New-HgsGuardian -ErrorAction SilentlyContinue)) { Write-Host 'this computer has no Host Guardian client: no case can run'; Remove-HvWork; exit 1 }
$null = Use-HvLib 'ops'
$null = Import-HvFunctions (Join-Path $base 'guardian/src/lib.txt')

$grantScript = [IO.File]::ReadAllText((Join-Path $base 'guardian/scripts/vm_tpm_grant_host.ps1'))
$m = [regex]::Match($grantScript, "\`$HvRunText = .*?FromBase64String\('([^']+)'\)")
if (-not $m.Success) { throw 'vm_tpm_grant_host.ps1 carries no runner text; run gen.sh' }
$global:HvRunSha = Get-Sha256Text ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value)))
$runnerDir = Get-RunnerFolder
$store = 'Cert:\LocalMachine\Shielded VM Local Certificates'
$hadLocal = @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ceq 'UntrustedGuardian' }).Count -gt 0
$certsBefore = @(Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Thumbprint })
# The operations of the copy cases, whose one-time keys the clean-up deletes when a case stopped before the receive did.
$copyOps = New-Object System.Collections.Generic.List[string]

# ---- helpers
function Show-Entries {
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        $x = Read-OpEntry $id
        $st = (@($x.steps) | ForEach-Object { [string]$_.name + '=' + [string]$_.state }) -join ' '
        Write-Host ('    entry ' + $id.Substring(0, 8) + ' ' + [string]$x.kind + ' ' + [string]$x.state + ' [' + $st + '] error ' + (ConvertTo-Json -InputObject $x.error -Compress -Depth 4))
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
function Test-Entry([string]$Id) { return (@(Get-OpSubKeyNames 'Ops') -contains $Id) }
function Get-Kp($Vm) { return (Get-GdBytesSha ([byte[]](Hyper-V\Get-VMKeyProtector -VM (Hyper-V\Get-VM -Id $Vm.Id)))) }
function Get-Status($Vm) { return (Invoke-HvScript 'guardian' 'vm_tpm_status' @{ vmId = [string]$Vm.Id; vmName = [string]$Vm.Name }) }
function Stop-TpmVm($Vm) {
    if ([string](Hyper-V\Get-VM -Id $Vm.Id).State -ne 'Off') { Hyper-V\Stop-VM -VM (Hyper-V\Get-VM -Id $Vm.Id) -TurnOff -Force }
}
# A Generation 2 VM with no disk and its TPM on, protected by this host's own guardian (it is made when the host has none).
function New-TpmVm([string]$Label) {
    $vm = Hyper-V\New-VM -Name (New-HvName $Label) -Generation 2 -MemoryStartupBytes 256MB -NoVHD -Path (New-HvFolder $Label)
    Hyper-V\Set-VMKeyProtector -VM $vm -NewLocalKeyProtector
    Hyper-V\Enable-VMTPM -VM $vm
    return (Hyper-V\Get-VM -Id $vm.Id)
}
function Remove-OwnCerts([string[]]$Thumbs) {
    foreach ($t in $Thumbs) {
        if ($certsBefore -contains $t) { continue }
        $c = Get-Item -LiteralPath (Join-Path $store $t) -ErrorAction SilentlyContinue
        if ($null -ne $c) { Remove-Item -LiteralPath $c.PSPath -DeleteKey -Force }
    }
}
# Another host's guardian as the server reads it there: its public part (base64) and its two thumbprints. None of its keys stays here.
function New-OtherHost([string]$Label) {
    $name = New-HvName $Label
    $g = HgsClient\New-HgsGuardian -Name $name -GenerateCertificates
    $gd = ConvertTo-GdGuardian $g (Get-GdStoreCerts)
    $file = Join-Path $script:HvWork ($name + '.xml')
    HgsClient\Export-HgsGuardian -InputObject $g -Path $file
    $bytes = [IO.File]::ReadAllBytes($file)
    Remove-Item -LiteralPath $file -Force
    # Remove-HgsGuardian writes a $null to the pipeline (it would become this function's first result) and warns that the certificates stay
    $null = HgsClient\Remove-HgsGuardian -Name $name -WarningAction SilentlyContinue
    Remove-OwnCerts @($gd.signingThumbprint, $gd.encryptionThumbprint)
    Check "no key of $name is here" (Test-GdKeyHere (Get-GdStoreCerts) $gd.encryptionThumbprint) $false
    return [pscustomobject]@{ label = $Label; host = $name; sign = $gd.signingThumbprint; enc = $gd.encryptionThumbprint; metadata = [Convert]::ToBase64String($bytes) }
}
# The request the server sends for a grant: what the operator sent, and the other host's guardian it injects.
function Get-GrantParams($Vm, $B, [bool]$Start = $true) {
    $op = [guid]::NewGuid().ToString()
    return @{
        opId = $op; vmId = [string]$Vm.Id; vmName = [string]$Vm.Name; peerDeviceId = [guid]::NewGuid().ToString(); startVm = $Start
        _guardian = $B.metadata; _guardianThumbprints = @{ signing = $B.sign; encryption = $B.enc }; _guardianName = ('EasyRMM ' + $B.host + ' ' + $op.Substring(0, 8))
    }
}
function Invoke-Grant([hashtable]$P) { return (Invoke-HvScript 'guardian' 'vm_tpm_grant_host' $P) }
function Invoke-Op([string]$Action, [hashtable]$P) {
    $r = Invoke-HvScript 'ops' $Action $P
    if ($r.ok -ne $true) { throw "$Action refused: $(Get-HvCode $r): $($r.error.message)" }
    return $r
}
# Whether the one-time key of a copy's receive is on this host.
function Test-OneTimeKey([string]$Op) {
    $k = Open-GdKey (Get-GdKeyName $Op)
    if ($null -eq $k) { return $false }
    $k.Dispose()
    return $true
}
function Get-Imported($B) { return @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue | Where-Object { ([string]$_.Name).StartsWith('EasyRMM ' + $B.host + ' ', [StringComparison]::Ordinal) }) }

# ---- set up: a service that stands in for the agent (so the runner does not clean up after itself)
if (-not (New-GuardStandInAgent)) { Remove-HvWork; exit 0 }
try {
    foreach ($old in @(Get-CimInstance -ClassName Win32_Process | Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf('hvrun-', [StringComparison]::OrdinalIgnoreCase) -ge 0 })) { Stop-Process -Id ([int]$old.ProcessId) -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
    Remove-OpRegistry
    Initialize-OpRegistry
    # A host where no VM has had a TPM has no local guardian yet (Hyper-V makes UntrustedGuardian with the first local key protector), and
    # may have no guardian store at all. A hosted runner is such a host, so this case runs before this script makes any guardian; a computer
    # that had a local guardian before skips it.
    if ($hadLocal) {
        $script:HvCounts.skip++
        Write-Host 'skip [real] a host with no local guardian yet (this computer had one before)'
    } else {
        Case 'a host with no local guardian yet: the export refuses guardian_missing, and the host lists none' 'real' {
            $x = Invoke-HvScript 'guardian' 'guardian_export_public' @{}
            Check 'the export' (Get-HvCode $x) 'guardian_missing'
            Check 'it says how to make one' ([string]$x.error.message -match 'turn on the TPM of any virtual machine') $true
            $h = Invoke-HvScript 'guardian' 'host_guardians' @{}
            Check 'the read' @((Get-HvCode $h), $h.data.available) @('', $true)
            Check 'no local guardian' @($h.data.guardians | Where-Object { $_.local -eq $true }).Count 0
            Check 'the export left no file in the runner folder' @(Get-ChildItem -LiteralPath $runnerDir -Filter 'guardian-*.xml' -ErrorAction SilentlyContinue).Count 0
        }
    }
    $vmA = New-TpmVm 'tpm-a'
    $b1 = New-OtherHost 'host-b1'
    $b2 = New-OtherHost 'host-b2'

    Case 'the reads: a VM''s TPM, the host''s guardians and the export of its own guardian''s public part, which leaves no file' 'real' {
        $s = Get-Status $vmA
        Check 'the read' (Get-HvCode $s) ''
        Check 'the TPM is on and needs its protector' @($s.data.tpm, $s.data.needsProtector, $s.data.protector.readable, $s.data.hostCanOpen, $s.data.ownerHere) @($true, $true, $true, $true, $true)
        Check 'no other host was granted' @($s.data.protector.guardians).Count 0
        $h = Invoke-HvScript 'guardian' 'host_guardians' @{}
        $local = @($h.data.guardians | Where-Object { $_.local -eq $true })
        Check 'the host has its local guardian' @($local.Count, [string]$local[0].name) @(1, 'UntrustedGuardian')
        # a key protector holds its guardians' certificates, not their names: the owner is this host's guardian by its two thumbprints
        Check 'the owner has no name in the protector' ([string]$s.data.protector.owner.name) ''
        Check 'the owner is this host''s guardian' @([string]$s.data.protector.owner.signingThumbprint, [string]$s.data.protector.owner.encryptionThumbprint) @([string]$local[0].signingThumbprint, [string]$local[0].encryptionThumbprint)
        $x = Invoke-HvScript 'guardian' 'guardian_export_public' @{}
        Check 'the export' (Get-HvCode $x) ''
        Check 'the export is the local guardian' @([string]$x.data.signingThumbprint, [string]$x.data.encryptionThumbprint) @([string]$local[0].signingThumbprint, [string]$local[0].encryptionThumbprint)
        $bytes = [Convert]::FromBase64String([string]$x.data.metadata)
        Check 'its length and hash' @([int]$x.data.length, [string]$x.data.sha256) @($bytes.Length, (Get-GdBytesSha $bytes))
        $meta = Read-GdMetadata $bytes
        Check 'it holds the public part only' @($meta.ok, $meta.signing) @($true, [string]$local[0].signingThumbprint)
        Check 'no private key is in it' ([Text.Encoding]::UTF8.GetString($bytes).IndexOf('PRIVATE KEY', [StringComparison]::OrdinalIgnoreCase)) (-1)
        Check 'the export left no file in the runner folder' @(Get-ChildItem -LiteralPath $runnerDir -Filter 'guardian-*.xml' -ErrorAction SilentlyContinue).Count 0
    }

    Case 'refusals before anything is written: a running VM, a guardian that is not the one read, one whose key is here, a name the server does not make, a TPM that is off' 'real' {
        Hyper-V\Start-VM -VM $vmA
        $q = Get-GrantParams $vmA $b1
        $r = Invoke-Grant $q
        Check 'a running VM' (Get-HvCode $r) 'vm_must_be_off'
        Check 'no entry for it' (Test-Entry $q.opId) $false
        Stop-TpmVm $vmA
        # (the start gave the protector new bytes: Hyper-V does that at every start)
        $kp = Get-Kp $vmA
        $q = Get-GrantParams $vmA $b1
        $q._guardianThumbprints = @{ signing = $b2.sign; encryption = $b1.enc }
        Check 'other thumbprints' (Get-HvCode (Invoke-Grant $q)) 'guardian_mismatch'
        $q = Get-GrantParams $vmA $b1
        $q._guardian = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('<Metadata>not a guardian</Metadata>'))
        Check 'not a guardian' (Get-HvCode (Invoke-Grant $q)) 'guardian_mismatch'
        $q = Get-GrantParams $vmA $b1
        $q._guardian = $b2.metadata
        Check 'another guardian than the thumbprints say' (Get-HvCode (Invoke-Grant $q)) 'guardian_mismatch'
        # this host's own guardian as "the other host": its private key is here, so it is not another host's
        $x = Invoke-HvScript 'guardian' 'guardian_export_public' @{}
        $own = [pscustomobject]@{ host = 'self'; sign = [string]$x.data.signingThumbprint; enc = [string]$x.data.encryptionThumbprint; metadata = [string]$x.data.metadata }
        Check 'a guardian whose key is here' (Get-HvCode (Invoke-Grant (Get-GrantParams $vmA $own))) 'guardian_mismatch'
        $q = Get-GrantParams $vmA $b1
        $q._guardianName = 'UntrustedGuardian'
        Check 'a name the server does not make' (Get-HvCode (Invoke-Grant $q)) 'invalid_params'
        $q = Get-GrantParams $vmA $b1
        $q.Remove('_guardian')
        Check 'no guardian sent' (Get-HvCode (Invoke-Grant $q)) 'invalid_params'
        $off = Hyper-V\New-VM -Name (New-HvName 'tpm-off') -Generation 2 -MemoryStartupBytes 256MB -NoVHD -Path (New-HvFolder 'tpm-off')
        Check 'a TPM that is off' (Get-HvCode (Invoke-Grant (Get-GrantParams $off $b1))) 'tpm_off'
        Check 'the protector was not touched' (Get-Kp $vmA) $kp
        Check 'no entry was written' @(Get-OpSubKeyNames 'Ops').Count 0
        Check 'no guardian was added' @(Get-Imported $b1).Count 0
    }

    Case 'tpm_owner_missing: the guardian that owns the TPM has no key on this host' 'real' {
        $vm = Hyper-V\New-VM -Name (New-HvName 'tpm-own') -Generation 2 -MemoryStartupBytes 256MB -NoVHD -Path (New-HvFolder 'tpm-own')
        $name = New-HvName 'owner'
        $g = HgsClient\New-HgsGuardian -Name $name -GenerateCertificates
        $gd = ConvertTo-GdGuardian $g (Get-GdStoreCerts)
        $kp = HgsClient\New-HgsKeyProtector -Owner $g -AllowUntrustedRoot
        Hyper-V\Set-VMKeyProtector -VM $vm -KeyProtector $kp.RawData
        Hyper-V\Enable-VMTPM -VM $vm
        $null = HgsClient\Remove-HgsGuardian -Name $name -WarningAction SilentlyContinue
        Remove-OwnCerts @($gd.signingThumbprint, $gd.encryptionThumbprint)
        $s = Get-Status $vm
        Check 'the read says this host neither owns nor opens it' @($s.data.protector.readable, $s.data.ownerHere, $s.data.hostCanOpen) @($true, $false, $false)
        $q = Get-GrantParams $vm $b1
        Check 'the grant' (Get-HvCode (Invoke-Grant $q)) 'tpm_owner_missing'
        Check 'no entry for it' (Test-Entry $q.opId) $false
    }

    Case 'the grant: the other host''s guardian is added, the VM still starts here, and a second grant is refused' 'real' {
        $before = Get-Kp $vmA
        $q = Get-GrantParams $vmA $b1
        $r = Invoke-Grant $q
        if ($r.ok -ne $true) { throw "the grant refused: $(Get-HvCode $r): $($r.error.message)" }
        Wait-State $q.opId 'succeeded'
        $e = Get-E $q.opId
        Check 'the steps' @(@($e.steps) | ForEach-Object { [string]$_.name + '=' + [string]$_.state }) @('import_guardian=done', 'grant=done', 'start=done')
        Check 'the VM runs here' ([string](Hyper-V\Get-VM -Id $vmA.Id).State) 'Running'
        $imp = @(Get-Imported $b1)
        Check 'the other host''s guardian was added once, by its public part' @($imp.Count, [bool]$imp[0].HasPrivateSigningKey) @(1, $false)
        Stop-TpmVm $vmA
        $s = Get-Status $vmA
        Check 'the protector names the other host' @(@($s.data.protector.guardians) | ForEach-Object { [string]$_.signingThumbprint }) @($b1.sign)
        Check 'this host still owns and opens it' @($s.data.ownerHere, $s.data.hostCanOpen) @($true, $true)
        Check 'the protector changed' ((Get-Kp $vmA) -ne $before) $true
        $h = Invoke-HvScript 'guardian' 'host_guardians' @{}
        $g = @($h.data.guardians | Where-Object { [string]$_.signingThumbprint -eq $b1.sign })
        Check 'the host lists it as EasyRMM''s, without its keys' @($g.Count, $g[0].local, $g[0].importedByEasyRMM, $g[0].encryptionKeyHere) @(1, $false, $true, $false)
        $q2 = Get-GrantParams $vmA $b1
        Check 'a second grant' (Get-HvCode (Invoke-Grant $q2)) 'already_granted'
        Check 'no entry for it' (Test-Entry $q2.opId) $false
    }

    Case 'Roll back before the VM ran puts the old key protector back byte for byte and removes the guardian it added' 'real' {
        $vm = New-TpmVm 'tpm-rb'
        $before = Get-Kp $vm
        # the start step fails (the host has not this much memory), so the entry is interrupted after the grant, with the VM off
        Hyper-V\Set-VMMemory -VM $vm -StartupBytes 64GB
        $q = Get-GrantParams $vm $b2
        $r = Invoke-Grant $q
        if ($r.ok -ne $true) { throw "the grant refused: $(Get-HvCode $r): $($r.error.message)" }
        Wait-State $q.opId 'interrupted'
        $e = Get-E $q.opId
        Check 'the steps' @(@($e.steps) | ForEach-Object { [string]$_.name + '=' + [string]$_.state }) @('import_guardian=done', 'grant=done', 'start=failed')
        Check 'its safe state' ([string]$e.safeState.code) 'tpm_grant.granted_off'
        Check 'the protector was granted' ((Get-Kp $vm) -ne $before) $true
        $null = Invoke-Op 'op_rollback' @{ opId = $q.opId; epoch = [int]$e.epoch; vmName = [string]$vm.Name; _registeredVmIds = @([string]$vm.Id) }
        Wait-State $q.opId 'rolled_back'
        Check 'the old protector, byte for byte' (Get-Kp $vm) $before
        Check 'the guardian it added is gone' @(Get-Imported $b2).Count 0
        Hyper-V\Set-VMMemory -VM $vm -StartupBytes 256MB
        Hyper-V\Start-VM -VM $vm
        Check 'the VM starts here' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
        Stop-TpmVm $vm
    }

    Case 'Roll back after the VM ran is refused with protector_changed and changes nothing; the VM still starts' 'real' {
        $vm = New-TpmVm 'tpm-pc'
        Hyper-V\Set-VMMemory -VM $vm -StartupBytes 64GB
        $q = Get-GrantParams $vm $b2
        $r = Invoke-Grant $q
        if ($r.ok -ne $true) { throw "the grant refused: $(Get-HvCode $r): $($r.error.message)" }
        Wait-State $q.opId 'interrupted'
        # the VM runs once with the granted protector: Hyper-V gives the protector new bytes when it starts
        Hyper-V\Set-VMMemory -VM $vm -StartupBytes 256MB
        Hyper-V\Start-VM -VM $vm
        Stop-TpmVm $vm
        $ran = Get-Kp $vm
        $e = Get-E $q.opId
        $null = Invoke-Op 'op_rollback' @{ opId = $q.opId; epoch = [int]$e.epoch; vmName = [string]$vm.Name; _registeredVmIds = @([string]$vm.Id) }
        Wait-Until 'the roll back to end' { $x = Get-E $q.opId; $x.state -eq 'interrupted' -and [int]$x.epoch -gt [int]$e.epoch } 180
        $e = Get-E $q.opId
        Check 'the reason' ([string]$e.error.code) 'protector_changed'
        Check 'the protector was not changed' (Get-Kp $vm) $ran
        Check 'the guardian it added is kept: the protector names it' @(Get-Imported $b2).Count 1
        Hyper-V\Start-VM -VM $vm
        Check 'the VM still starts here' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
        Stop-TpmVm $vm
        $c = Invoke-Op 'op_close' @{ opId = $q.opId; epoch = [int]$e.epoch }
        Check 'it is closed' ([string]$c.data.entry) 'closed'
    }

    # The other host of a copy is this host after the guardian's keys were taken away: the one-time key is made first (as the receive's key
    # step would on that host, which then uses the key by its name), the guardian is sent to it, and its certificates and keys are removed.
    Case 'the guardian copy: sent, received and imported not exportable, the one-time key gone; a tampered envelope and a key in use refused' 'real' {
        $src = HgsClient\New-HgsGuardian -Name (New-HvName 'copy-src') -GenerateCertificates
        $gd = ConvertTo-GdGuardian $src (Get-GdStoreCerts)
        Check 'a guardian made here is exportable' @((Test-GdExportable (Get-GdStoreCerts) $gd.signingThumbprint), (Test-GdExportable (Get-GdStoreCerts) $gd.encryptionThumbprint)) @($true, $true)
        $op = [guid]::NewGuid().ToString()
        $copyOps.Add($op)
        $k = New-GdKey (Get-GdKeyName $op)
        try { $pub = Get-GdKeyPublic $k } finally { $k.Dispose() }
        $thumbs = @{ signingThumbprint = $gd.signingThumbprint; encryptionThumbprint = $gd.encryptionThumbprint }
        $send = @{ device = 'ci'; pairOpId = $op; peerDeviceId = [guid]::NewGuid().ToString(); _receiveKey = $pub } + $thumbs
        $s = Invoke-HvScript 'guardian' 'guardian_send' $send
        if ($s.ok -ne $true) { throw "the send refused: $(Get-HvCode $s): $($s.error.message)" }
        $bytes = [Convert]::FromBase64String([string]$s.data.envelope)
        Check 'the envelope''s length, hash and key' @([int]$s.data.envelopeLength, [string]$s.data.envelopeSha256, [string]$s.data.keyId) @($bytes.Length, (Get-GdBytesSha $bytes), [string]$pub.keyId)
        Check 'it is an envelope' ([Text.Encoding]::ASCII.GetString($bytes, 0, 4)) 'ERGC'
        Check 'no private key in the clear in it' ([Text.Encoding]::UTF8.GetString($bytes).IndexOf('PRIVATE KEY', [StringComparison]::OrdinalIgnoreCase)) (-1)
        $wrong = $send.Clone()
        $wrong._receiveKey = @{ modulus = $pub.modulus; exponent = $pub.exponent; keyId = ('0' * 64) }
        Check 'a key not named by its SHA-256' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_send' $wrong)) 'invalid_params'
        HgsClient\Remove-HgsGuardian -Name ([string]$src.Name)
        Remove-OwnCerts @($gd.signingThumbprint, $gd.encryptionThumbprint)
        Check 'none of its keys is here now' @((Test-GdKeyHere (Get-GdStoreCerts) $gd.signingThumbprint), (Test-GdKeyHere (Get-GdStoreCerts) $gd.encryptionThumbprint)) @($false, $false)

        $name = 'EasyRMM ' + (New-HvName 'copy') + ' ' + $op.Substring(0, 8)
        $recv = @{ opId = $op; pairOpId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString(); sourceName = 'ci'; _guardianName = $name } + $thumbs
        $r = Invoke-HvScript 'guardian' 'guardian_receive' $recv
        if ($r.ok -ne $true) { throw "the receive refused: $(Get-HvCode $r): $($r.error.message)" }
        Wait-Until 'the receive to wait' { $x = Get-E $op; $x.state -eq 'running' -and (@($x.steps)[1].state -eq 'running') } 120
        $e = Get-E $op
        $out = @($e.outputs | Where-Object { [string]$_.kind -eq 'key' })
        Check 'it waits with the key made first, by its name' @($out.Count, [string]$out[0].publicKey.keyId, [string]$out[0].state) @(1, [string]$pub.keyId, 'exists')
        Check 'a second receive of the same guardian' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_receive' (@{ opId = [guid]::NewGuid().ToString(); pairOpId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString(); sourceName = 'ci'; _guardianName = $name } + $thumbs))) 'guardian_copy_open'

        $imp = @{ opId = $op; epoch = [int]$e.epoch; sourceName = 'ci' }
        $bad = [byte[]]$bytes.Clone()
        $bad[$bad.Length - 100] = $bad[$bad.Length - 100] -bxor 1
        Check 'a changed ciphertext (the MAC)' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_import' ($imp + @{ envelope = [Convert]::ToBase64String($bad) }))) 'envelope_invalid'
        $bad = [byte[]]$bytes.Clone()
        $bad[40] = $bad[40] -bxor 1
        Check 'a changed thumbprint in the header' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_import' ($imp + @{ envelope = [Convert]::ToBase64String($bad) }))) 'guardian_mismatch'
        Check 'another epoch' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_import' (@{ opId = $op; epoch = ([int]$e.epoch + 1); sourceName = 'ci'; envelope = [string]$s.data.envelope }))) 'stale_request'
        Check 'nothing was added' @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ceq $name }).Count 0

        $i = Invoke-HvScript 'guardian' 'guardian_import' ($imp + @{ envelope = [string]$s.data.envelope })
        if ($i.ok -ne $true) { throw "the import refused: $(Get-HvCode $i): $($i.error.message)" }
        Check 'the import' @([string]$i.data.guardianName, [int]$i.data.certificatesAdded, $i.data.exportable, $i.data.keyDeleted) @($name, 2, $false, $true)
        Wait-State $op 'succeeded'
        $certs = Get-GdStoreCerts
        Check 'both keys are here, not exportable' @((Test-GdKeyHere $certs $gd.signingThumbprint), (Test-GdKeyHere $certs $gd.encryptionThumbprint), (Test-GdExportable $certs $gd.signingThumbprint), (Test-GdExportable $certs $gd.encryptionThumbprint)) @($true, $true, $false, $false)
        Check 'the one-time key is gone' (Test-OneTimeKey $op) $false
        Check 'the journal says so' @((Get-E $op).outputs | Where-Object { [string]$_.kind -eq 'key' } | ForEach-Object { [string]$_.state }) @('gone')
        Check 'a replay' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_import' ($imp + @{ envelope = [string]$s.data.envelope }))) 'copy_not_waiting'
        $h = Invoke-HvScript 'guardian' 'host_guardians' @{}
        $g = @($h.data.guardians | Where-Object { [string]$_.signingThumbprint -eq $gd.signingThumbprint })
        Check 'the host lists the copy as EasyRMM''s, with its keys, not exportable' @($g.Count, [string]$g[0].name, $g[0].local, $g[0].exportable, $g[0].importedByEasyRMM) @(1, $name, $true, $false, $true)
        Check 'a copy is not sent on' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_send' $send)) 'guardian_not_exportable'

        # a VM this copy protects starts here, and the copy is not removed while the VM names it
        $vm = Hyper-V\New-VM -Name (New-HvName 'tpm-copy') -Generation 2 -MemoryStartupBytes 256MB -NoVHD -Path (New-HvFolder 'tpm-copy')
        $kp = HgsClient\New-HgsKeyProtector -Owner (HgsClient\Get-HgsGuardian -Name $name) -AllowUntrustedRoot
        Hyper-V\Set-VMKeyProtector -VM $vm -KeyProtector $kp.RawData
        Hyper-V\Enable-VMTPM -VM $vm
        Hyper-V\Start-VM -VM $vm
        Check 'the VM starts with the copied guardian' ([string](Hyper-V\Get-VM -Id $vm.Id).State) 'Running'
        Stop-TpmVm $vm
        $rm = @{ device = 'ci' } + $thumbs
        $u = Invoke-HvScript 'guardian' 'guardian_remove' $rm
        Check 'the copy while a VM names it' @((Get-HvCode $u), ([string]$u.error.message).Contains([string]$vm.Name)) @('guardian_in_use', $true)
        $x = Invoke-HvScript 'guardian' 'guardian_export_public' @{}
        Check 'a guardian EasyRMM did not add' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_remove' @{ device = 'ci'; signingThumbprint = [string]$x.data.signingThumbprint; encryptionThumbprint = [string]$x.data.encryptionThumbprint })) 'guardian_not_imported'
        Hyper-V\Remove-VM -VM (Hyper-V\Get-VM -Id $vm.Id) -Force
        $u = Invoke-HvScript 'guardian' 'guardian_remove' $rm
        if ($u.ok -ne $true) { throw "the remove refused: $(Get-HvCode $u): $($u.error.message)" }
        Check 'the removal' @([string]$u.data.name, $u.data.keysDeleted, [int]$u.data.certificatesRemoved) @($name, $true, 2)
        Check 'the guardian is gone' @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ceq $name }).Count 0
        Check 'its keys are gone' @((Test-GdKeyHere (Get-GdStoreCerts) $gd.signingThumbprint), (Test-GdKeyHere (Get-GdStoreCerts) $gd.encryptionThumbprint)) @($false, $false)
    }

    Case 'a canceled copy: the receive is released before an envelope came, its one-time key is deleted and nothing is added' 'real' {
        $op = [guid]::NewGuid().ToString()
        $copyOps.Add($op)
        $thumbs = @{ signingThumbprint = $b1.sign; encryptionThumbprint = $b1.enc }
        $name = 'EasyRMM ' + (New-HvName 'cancel') + ' ' + $op.Substring(0, 8)
        $r = Invoke-HvScript 'guardian' 'guardian_receive' (@{ opId = $op; pairOpId = [guid]::NewGuid().ToString(); peerDeviceId = [guid]::NewGuid().ToString(); sourceName = 'ci'; _guardianName = $name } + $thumbs)
        if ($r.ok -ne $true) { throw "the receive refused: $(Get-HvCode $r): $($r.error.message)" }
        Wait-Until 'the receive to wait' { $x = Get-E $op; $x.state -eq 'running' -and (@($x.steps)[1].state -eq 'running') } 120
        Check 'its one-time key is there' (Test-OneTimeKey $op) $true
        $e = Get-E $op
        $null = Invoke-Op 'op_pair_end' @{ opId = $op; epoch = [int]$e.epoch }
        Wait-Until 'the receive to end' { (Get-E $op).state -ne 'running' } 120
        Check 'the one-time key is gone' (Test-OneTimeKey $op) $false
        Check 'nothing was added' @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue | Where-Object { [string]$_.Name -ceq $name }).Count 0
        Check 'an import after the cancel' (Get-HvCode (Invoke-HvScript 'guardian' 'guardian_import' @{ opId = $op; epoch = [int](Get-E $op).epoch; sourceName = 'ci'; envelope = 'RVJHQw==' })) 'copy_not_waiting'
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
    $left = New-Object System.Collections.Generic.List[string]
    foreach ($id in $copyOps) {
        if (Test-OneTimeKey $id) { $null = Remove-GdKey (Get-GdKeyName $id) }
        if (Test-OneTimeKey $id) { $left.Add("one-time key of $id") }
    }
    foreach ($x in @(Remove-HvReal)) { $left.Add($x) }
    # the guardians the cases made and added, and the host's own when it had none before; then every certificate that was not there before
    foreach ($g in @(HgsClient\Get-HgsGuardian -ErrorAction SilentlyContinue)) {
        $n = [string]$g.Name
        if ($n.StartsWith('hvci-', [StringComparison]::Ordinal) -or $n.StartsWith('EasyRMM hvci-', [StringComparison]::Ordinal) -or (-not $hadLocal -and $n -ceq 'UntrustedGuardian')) {
            try { $null = HgsClient\Remove-HgsGuardian -Name $n -WarningAction SilentlyContinue } catch { $left.Add("guardian ${n}: $($_.Exception.Message)") }
        }
    }
    foreach ($c in @(Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue)) {
        if ($certsBefore -notcontains [string]$c.Thumbprint) {
            try { Remove-Item -LiteralPath $c.PSPath -DeleteKey -Force } catch { $left.Add("certificate $($c.Thumbprint): $($_.Exception.Message)") }
        }
    }
    foreach ($x in $left) { Write-Host "LEFT BEHIND: $x"; $script:HvCounts.fail++ }
    Remove-HvWork
}

$c = $script:HvCounts
Write-Host "guardian proofs: $($c.pass) passed, $($c.fail) failed, $($c.skip) skipped"
if ($c.pass + $c.fail -lt 1) { Write-Host 'no case ran'; exit 1 }
if ($c.fail -gt 0) { exit 1 }
exit 0
