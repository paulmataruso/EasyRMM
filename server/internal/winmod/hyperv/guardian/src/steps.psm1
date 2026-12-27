# W3-6a: the steps of the per-VM grant (ADR-0115 section 8.4; contract section 6.6), kind tpm_grant: import_guardian, grant, start. The runner
# imports this file by its SHA-256 and calls Invoke-Step-<kind>-<step>, Test-Step-..., Undo-<rollback> and Get-Safe-<kind>. It runs as SYSTEM
# in the runner, which has no $p: nothing here reads a parameter.
#
# Hyper-V gives the key protector new bytes every time the virtual machine starts (found on HV1, W3-6a; the guardians stay). So the bytes
# saved before the grant can be put back only while the protector is still the one the grant wrote: once the virtual machine has run with
# it, the old bytes would lock the TPM (Start-VM then fails with 0xC000A002). Roll back checks that first, and changes nothing otherwise.

# ==== guardians (W3-6a): the block between the two "====" lines is the same in src/lib.txt and in src/steps.psm1, and a test compares them ====
# The steps file runs in the runner, where there is no $p, so nothing here reads a parameter: every value comes in as an argument.
# A guardian is known by its two certificate thumbprints (upper-case hex); its name is a label that anyone can repeat.
function Test-GdClient { return ($null -ne (Get-Module -ListAvailable -Name HgsClient)) }
# The certificates of the HGS client's own machine store, where the local guardians' keys are (S6). An empty list when there is none.
function Get-GdStoreCerts {
    $path = 'Cert:\LocalMachine\Shielded VM Local Certificates'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-ChildItem -LiteralPath $path -ErrorAction SilentlyContinue)
}
# The guardians on this host. They are kept in the store above: a host where no TPM was ever turned on and no guardian made may not have
# the store yet, and has no guardian then (the HGS client is not asked).
function Get-GdGuardianList {
    if (-not (Test-Path -LiteralPath 'Cert:\LocalMachine\Shielded VM Local Certificates')) { return @() }
    return @(HgsClient\Get-HgsGuardian -ErrorAction Stop)
}
function ConvertTo-GdThumb($Cert) {
    if ($null -eq $Cert) { return '' }
    return ([string]$Cert.Thumbprint).ToUpperInvariant()
}
# Whether this host holds the private key of the certificate with this thumbprint. A guardian object's own certificates never say (their
# HasPrivateKey is false even for the local guardian), so the store is read.
function Test-GdKeyHere($Certs, [string]$Thumb) {
    if ($Thumb -eq '') { return $false }
    foreach ($c in @($Certs)) {
        if ((ConvertTo-GdThumb $c) -ceq $Thumb -and $c.HasPrivateKey -eq $true) { return $true }
    }
    return $false
}
# One guardian (of the HGS client, or the owner or a guardian of a key protector) as the reads show it: public data only.
function ConvertTo-GdGuardian($G, $Certs) {
    $sign = Get-Prop $G 'SigningCertificate'
    $enc = Get-Prop $G 'EncryptionCertificate'
    $st = ConvertTo-GdThumb $sign
    $et = ConvertTo-GdThumb $enc
    $until = $null
    if ($null -ne $sign) { $until = Get-UtcText $sign.NotAfter }
    return [ordered]@{
        name = [string](Get-Prop $G 'Name')
        signingThumbprint = $st
        encryptionThumbprint = $et
        signingKeyHere = (Test-GdKeyHere $Certs $st)
        encryptionKeyHere = (Test-GdKeyHere $Certs $et)
        notAfter = $until
    }
}
function Get-GdBytesSha([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}
# The VM's key protector as Hyper-V gives it: an empty array for a VM that has none.
function Get-GdProtectorBytes($Vm) {
    $b = Hyper-V\Get-VMKeyProtector -VM $Vm -ErrorAction Stop
    if ($null -eq $b) { return ,([byte[]]@()) }
    return ,([byte[]]$b)
}
# What a key protector says: {readable, length, sha256, owner, guardians}. One the HGS client cannot read is readable false, never an error.
function Read-GdProtector([byte[]]$Bytes, $Certs) {
    $r = [ordered]@{ readable = $false; length = $Bytes.Length; sha256 = ''; owner = $null; guardians = @() }
    if ($Bytes.Length -eq 0) { return $r }
    $r.sha256 = Get-GdBytesSha $Bytes
    $kp = $null
    try { $kp = HgsClient\ConvertTo-HgsKeyProtector -Bytes $Bytes -ErrorAction Stop } catch { return $r }
    $owner = Get-Prop $kp 'Owner'
    if ($null -eq $owner) { return $r }
    $r.owner = ConvertTo-GdGuardian $owner $Certs
    $list = @()
    foreach ($g in @(Get-Prop $kp 'Guardians')) { if ($null -ne $g) { $list += ,(ConvertTo-GdGuardian $g $Certs) } }
    $r.guardians = $list
    $r.readable = $true
    return $r
}
# This host opens the protector when it holds the private encryption key of its owner or of one of its guardians.
function Test-GdOpensHere($Kp) {
    if (-not $Kp.readable) { return $false }
    if ($Kp.owner.encryptionKeyHere) { return $true }
    foreach ($g in @($Kp.guardians)) { if ($g.encryptionKeyHere) { return $true } }
    return $false
}
# Grant-HgsKeyProtectorAccess signs the new protector as its owner: this host must hold both of the owner's private keys.
function Test-GdOwnerHere($Kp) {
    return ($Kp.readable -and $Kp.owner.signingKeyHere -and $Kp.owner.encryptionKeyHere)
}
# The owner or a guardian of the protector has these two thumbprints.
function Test-GdNames($Kp, [string]$Sign, [string]$Enc) {
    if (-not $Kp.readable) { return $false }
    foreach ($g in @(@($Kp.owner) + @($Kp.guardians))) {
        if ($g.signingThumbprint -ceq $Sign -and $g.encryptionThumbprint -ceq $Enc) { return $true }
    }
    return $false
}
# The guardians of this host's HGS client that have these two thumbprints.
function Find-GdGuardian([string]$Sign, [string]$Enc) {
    $out = @()
    foreach ($g in @(Get-GdGuardianList)) {
        if ((ConvertTo-GdThumb (Get-Prop $g 'SigningCertificate')) -ceq $Sign -and (ConvertTo-GdThumb (Get-Prop $g 'EncryptionCertificate')) -ceq $Enc) { $out += $g }
    }
    return $out
}
# ==== end of the shared block ====

function Get-GdStepVm($E) { return (Get-TargetVm ([string]$E.params.vmId) '') }
function Test-GdGuardianName([string]$Name) { return ($Name -cmatch '^EasyRMM [A-Za-z0-9-]{1,40} [0-9a-f]{8}$') }
# The key protector as it was before the grant: its bytes are kept in the journal, next to the entry (one more value of the entry's key,
# so they go with it), and the entry holds only their SHA-256 and length.
function Read-GdSaved($E) {
    $text = Get-OpValue ('Ops\' + [string]$E.opId) 'protector'
    if ($null -eq $text -or [string]$text -eq '') { return $null }
    return ,([Convert]::FromBase64String([string]$text))
}
function Save-GdSaved($E, [byte[]]$Bytes) {
    $mx = Lock-OpJournal
    try { Set-OpValue ('Ops\' + [string]$E.opId) 'protector' ([Convert]::ToBase64String($Bytes)) } finally { Unlock-OpJournal $mx }
    Set-Prop $E.params 'savedSha256' (Get-GdBytesSha $Bytes)
    Set-Prop $E.params 'savedLength' $Bytes.Length
    $null = Save-OpEntry $E $false
}
# The guardian this operation imported: the one with its name and the other host's thumbprints, and no private key here.
function Get-GdOwnGuardian($E) {
    $name = [string]$E.params.guardianName
    foreach ($g in @(Find-GdGuardian ([string]$E.params.guardianSigning) ([string]$E.params.guardianEncryption))) {
        if (([string](Get-Prop $g 'Name')).Equals($name, [StringComparison]::Ordinal) -and (Get-Prop $g 'HasPrivateSigningKey') -ne $true) { return $g }
    }
    return $null
}
# Another grant of this host that is open, or that ended with the other host's access in place, uses the guardian too (it found it there and
# imported none): then it stays. Key protectors of other virtual machines are not read. Hyper-V does not need the guardian once a protector
# names it (S6); EasyRMM keeps it for a later grant to the same host.
function Test-GdGuardianUsed($E) {
    foreach ($id in @(Get-OpSubKeyNames 'Ops')) {
        if ($id -eq [string]$E.opId) { continue }
        $o = $null
        try { $o = Read-OpEntry $id } catch { $o = $null }
        if ($null -eq $o -or [string]$o.kind -ne 'tpm_grant') { continue }
        if ([string]$o.state -eq 'rolled_back' -or [string]$o.state -eq 'failed' -or [string]$o.state -eq 'canceled') { continue }
        if ([string](Get-Prop $o.params 'guardianSigning') -ceq [string]$E.params.guardianSigning -and [string](Get-Prop $o.params 'guardianEncryption') -ceq [string]$E.params.guardianEncryption) { return $true }
    }
    return $false
}
function Remove-GdOwnGuardian($E) {
    $g = Get-GdOwnGuardian $E
    if ($null -eq $g) { return }
    if (Test-GdGuardianUsed $E) { return }
    # Remove-HgsGuardian writes a $null to the pipeline: it is dropped here, so this function returns nothing.
    $null = HgsClient\Remove-HgsGuardian -Name ([string]$E.params.guardianName) -ErrorAction Stop -WarningAction SilentlyContinue
    foreach ($o in @($E.outputs)) { if ([string]$o.kind -eq 'guardian') { Set-Prop $o 'state' 'gone' } }
    $null = Save-OpEntry $E $false
}

# ---- import_guardian: the other host's public guardian, from the journal, through a file of EasyRMM's own ----
function Test-Step-tpm_grant-import_guardian($E, $Step, $X) {
    if (@(Find-GdGuardian ([string]$E.params.guardianSigning) ([string]$E.params.guardianEncryption)).Count -ge 1) { return 'done' }
    return 'notdone'
}
function Invoke-Step-tpm_grant-import_guardian($E, $Step, $X) {
    $sign = [string]$E.params.guardianSigning
    $enc = [string]$E.params.guardianEncryption
    $name = [string]$E.params.guardianName
    if (-not (Test-GdGuardianName $name) -or $sign -eq '' -or $enc -eq '') { Stop-With 'invalid_params' 'The journal does not hold the other host''s guardian.' }
    if (@(Find-GdGuardian $sign $enc).Count -ge 1) {
        # The other host's guardian is here already (an earlier grant, or an administrator): it is used as it is, and never removed by this operation.
        Set-Prop $E.params 'guardianMetadata' $null
        $null = Save-OpEntry $E $false
        return @{ skip = $true }
    }
    foreach ($g in @(Get-GdGuardianList)) {
        if (([string](Get-Prop $g 'Name')).Equals($name, [StringComparison]::Ordinal)) { Stop-With 'exists' 'A guardian with the name EasyRMM gives this one is already on this host, with other certificates. Nothing was changed.' }
    }
    if ([string](Get-Prop $E.params 'guardianMetadata') -eq '') { Stop-With 'guardian_mismatch' 'The journal no longer holds the other host''s guardian, and it is not on this host. Nothing was changed. Start the grant again.' }
    $bytes = [Convert]::FromBase64String([string]$E.params.guardianMetadata)
    $i = Add-OpOutput $E 'guardian' $name ([int]$Step.index) $false $null
    $null = Save-OpEntry $E $false
    $file = Join-Path (Get-RunnerFolder) ('guardian-' + [string]$E.opId + '.xml')
    try {
        [System.IO.File]::WriteAllBytes($file, $bytes)
        $null = HgsClient\Import-HgsGuardian -Path $file -Name $name -AllowUntrustedRoot -ErrorAction Stop
    } finally { $null = Remove-OwnFile $file }
    if ($null -eq (Get-GdOwnGuardian $E)) {
        # What was imported is not the guardian the journal names (other thumbprints, or a private key with it), so Remove-GdOwnGuardian
        # would leave it. The name was free before the import (checked above), so the guardian with this name is the one just imported.
        foreach ($g in @(Get-GdGuardianList)) {
            if (([string](Get-Prop $g 'Name')).Equals($name, [StringComparison]::Ordinal)) { $null = HgsClient\Remove-HgsGuardian -Name $name -ErrorAction Stop -WarningAction SilentlyContinue }
        }
        Set-Prop @($E.outputs)[$i] 'state' 'gone'
        $null = Save-OpEntry $E $false
        Stop-With 'guardian_mismatch' 'The guardian Hyper-V imported is not the other host''s public guardian, so it was removed. Nothing else was changed.'
    }
    Set-Prop @($E.outputs)[$i] 'state' 'exists'
    Set-Prop $E.params 'guardianMetadata' $null
    $null = Save-OpEntry $E $false
    return @{ done = $true }
}
function Undo-remove_guardian($E, $Step, $Ids) { Remove-GdOwnGuardian $E }

# ---- grant: the key protector with the other host added, set while the virtual machine is off ----
function Test-Step-tpm_grant-grant($E, $Step, $X) {
    $kp = Read-GdProtector (Get-GdProtectorBytes (Get-GdStepVm $E)) (Get-GdStoreCerts)
    if ((Test-GdNames $kp ([string]$E.params.guardianSigning) ([string]$E.params.guardianEncryption)) -and $kp.owner.signingThumbprint -ceq [string]$E.params.ownerSigning) { return 'done' }
    return 'notdone'
}
function Invoke-Step-tpm_grant-grant($E, $Step, $X) {
    $vm = Get-GdStepVm $E
    if ((ConvertTo-EnumText $vm.State) -ne 'off') { Stop-With 'vm_must_be_off' 'Turn the virtual machine off first; Hyper-V does not allow this change while it runs.' }
    $certs = Get-GdStoreCerts
    $bytes = Get-GdProtectorBytes $vm
    $sha = Get-GdBytesSha $bytes
    $saved = Read-GdSaved $E
    if ($null -eq $saved) {
        Save-GdSaved $E $bytes
    } elseif ((Get-GdBytesSha $saved) -cne $sha) {
        Stop-With 'protector_changed' 'The key protector changed after this operation saved it, so it was not changed again. Read the virtual machine''s TPM and decide.'
    }
    $kp = Read-GdProtector $bytes $certs
    if (-not (Test-GdOwnerHere $kp) -or $kp.owner.signingThumbprint -cne [string]$E.params.ownerSigning) {
        Stop-With 'tpm_owner_missing' 'This host does not hold the keys of the guardian that owns this virtual machine''s TPM, so it cannot let another host open it. Nothing was changed.'
    }
    $peer = @(Find-GdGuardian ([string]$E.params.guardianSigning) ([string]$E.params.guardianEncryption))
    if ($peer.Count -lt 1) { Stop-With 'guardian_mismatch' 'The other host''s guardian is not on this host any more. Nothing was changed.' }
    $old = HgsClient\ConvertTo-HgsKeyProtector -Bytes $bytes -ErrorAction Stop
    $made = HgsClient\Grant-HgsKeyProtectorAccess -KeyProtector $old -Guardian $peer[0] -AllowUntrustedRoot -ErrorAction Stop
    $new = [byte[]]$made.RawData
    # The new protector is checked before it is set: the same owner, whose keys are here (so this host still opens it), and the other host named.
    $check = Read-GdProtector $new $certs
    if (-not (Test-GdOwnerHere $check) -or $check.owner.signingThumbprint -cne $kp.owner.signingThumbprint -or -not (Test-GdOpensHere $check) -or
        -not (Test-GdNames $check ([string]$E.params.guardianSigning) ([string]$E.params.guardianEncryption))) {
        Stop-With 'command_failed' 'The key protector the Host Guardian client made is not one this host can still open, so it was not set. Nothing was changed.'
    }
    Set-Prop $E.params 'grantedSha256' (Get-GdBytesSha $new)
    $null = Save-OpEntry $E $false
    try { Hyper-V\Set-VMKeyProtector -VM $vm -KeyProtector $new -ErrorAction Stop } catch {
        if ([string]$_.CategoryInfo.Category -eq 'InvalidOperation') { Stop-With 'vm_must_be_off' 'Turn the virtual machine off first; Hyper-V does not allow this change while it runs.' }
        Stop-ForHyperVError $_
    }
    if ((Get-GdBytesSha (Get-GdProtectorBytes (Get-GdStepVm $E))) -cne [string]$E.params.grantedSha256) {
        Stop-With 'command_failed' 'Hyper-V did not keep the new key protector. Read the virtual machine''s TPM before you go on.'
    }
    return @{ done = $true }
}
# Roll back puts the saved bytes back, byte for byte, while the protector is still the one the grant set (or the old one, when the set never
# happened). Once the virtual machine has run, Hyper-V has made new bytes, and the old ones would lock the TPM: nothing is changed then.
function Undo-restore_protector($E, $Step, $Ids) {
    $saved = Read-GdSaved $E
    if ($null -eq $saved) { return }
    $savedSha = Get-GdBytesSha $saved
    $vm = Get-GdStepVm $E
    $sha = Get-GdBytesSha (Get-GdProtectorBytes $vm)
    if ($sha -ceq $savedSha) { return }
    $granted = [string](Get-Prop $E.params 'grantedSha256')
    if ($granted -eq '' -or $sha -cne $granted) {
        Stop-With 'protector_changed' 'The virtual machine has run since the grant, and Hyper-V gave its key protector new bytes then. Putting the old bytes back would lock its TPM, so nothing was changed: this host and the other host can both open it. Close the operation.'
    }
    if ((ConvertTo-EnumText $vm.State) -ne 'off') { Stop-With 'vm_must_be_off' 'Turn the virtual machine off first; Hyper-V does not allow this change while it runs.' }
    try { Hyper-V\Set-VMKeyProtector -VM $vm -KeyProtector $saved -ErrorAction Stop } catch { Stop-ForHyperVError $_ }
    if ((Get-GdBytesSha (Get-GdProtectorBytes (Get-GdStepVm $E))) -cne $savedSha) {
        Stop-With 'command_failed' 'Hyper-V did not take the saved key protector back. Read the virtual machine''s TPM before you go on.'
    }
}

# ---- start: the proof that this host still opens the TPM ----
function Test-Step-tpm_grant-start($E, $Step, $X) {
    $state = ConvertTo-EnumText (Get-GdStepVm $E).State
    if ($state -eq 'running' -or $state -eq 'starting') { return 'done' }
    return 'notdone'
}
function Invoke-Step-tpm_grant-start($E, $Step, $X) {
    if ($E.params.startVm -ne $true) { return @{ skip = $true } }
    $vm = Get-GdStepVm $E
    try { Hyper-V\Start-VM -VM $vm -ErrorAction Stop } catch { Stop-ForHyperVError $_ }
    return @{ done = $true }
}

function Get-Safe-tpm_grant($E) {
    $state = @{}
    foreach ($s in @($E.steps)) { $state[[string]$s.name] = [string]$s.state }
    if ($state['grant'] -eq 'done') {
        if ($state['start'] -eq 'done' -or $state['start'] -eq 'skipped') {
            return [pscustomobject]@{ code = 'tpm_grant.granted'; text = 'The other host can open this virtual machine''s TPM, and this host still can.' }
        }
        return [pscustomobject]@{ code = 'tpm_grant.granted_off'; text = 'The other host can open this virtual machine''s TPM, and this host still can. The virtual machine is off. Resume starts it; Roll back puts the old key protector back, byte for byte, while the virtual machine has not run since.' }
    }
    if ($state['grant'] -ne 'pending' -and $state['grant'] -ne 'rolled_back') {
        return [pscustomobject]@{ code = 'tpm_grant.granting'; text = 'The key protector is the old one or the granted one; this host opens both. Resume checks which and goes on; Roll back puts the old one back.' }
    }
    if ($state['import_guardian'] -eq 'done') {
        return [pscustomobject]@{ code = 'tpm_grant.imported'; text = 'The other host''s guardian (its public part) is on this host; the virtual machine is not changed. Resume goes on; Roll back removes that guardian.' }
    }
    return [pscustomobject]@{ code = 'tpm_grant.start'; text = 'Nothing has been changed yet.' }
}
