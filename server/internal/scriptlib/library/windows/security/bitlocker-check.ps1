<#
.SYNOPSIS
Shows the BitLocker state of every volume and fails when the system volume is not protected.

.DESCRIPTION
EasyRMM built-in script win.security.bitlocker-check. Read-only. It lists the kinds of key protectors a volume has
and never reads a recovery password or a key.
Exit code 0: BitLocker protects the system volume. Exit code 1: it does not, or BitLocker is not available here.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Calls a method of a volume's BitLocker object; $null when BitLocker refuses (a locked volume, for one).
function Invoke-VolumeMethod {
    param($Volume, [string]$Name, [hashtable]$Arguments)
    try {
        if ($null -ne $Arguments) {
            $answer = Invoke-CimMethod -InputObject $Volume -MethodName $Name -Arguments $Arguments -ErrorAction Stop
        } else {
            $answer = Invoke-CimMethod -InputObject $Volume -MethodName $Name -ErrorAction Stop
        }
    } catch {
        return $null
    }
    if ([uint32]$answer.ReturnValue -ne 0) { return $null }
    $answer
}

# BitLocker's numbers as plain integers; -1 for one it does not give. Of a locked volume it gives the largest number
# there is, which stands for "unknown".
function ConvertTo-Code {
    param($Value)
    if ($null -eq $Value -or [double]$Value -gt 100000) { return -1 }
    [int]$Value
}

$conversionNames = @{ 0 = 'not encrypted'; 1 = 'fully encrypted'; 2 = 'encrypting'; 3 = 'decrypting'; 4 = 'encryption paused'; 5 = 'decryption paused' }
$methodNames = @{
    0 = 'none'; 1 = 'AES 128 with diffuser'; 2 = 'AES 256 with diffuser'; 3 = 'AES 128'; 4 = 'AES 256'
    5 = 'hardware encryption'; 6 = 'XTS-AES 128'; 7 = 'XTS-AES 256'
}
# The kinds of key protector, by BitLocker's number. Kind 3 is the 48-digit recovery password: only that one
# exists is reported, its digits are never asked for.
$protectorNames = @{
    0 = 'other'; 1 = 'TPM'; 2 = 'external key'; 3 = 'recovery password'; 4 = 'TPM and PIN'; 5 = 'TPM and startup key'
    6 = 'TPM, PIN and startup key'; 7 = 'certificate'; 8 = 'password'; 9 = 'TPM certificate'; 10 = 'directory account'
}
$kindNames = @{ 0 = 'system'; 1 = 'data'; 2 = 'removable' }

$systemDrive = $env:SystemDrive
$volumes = $null
try {
    $volumes = @(Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -ErrorAction Stop)
} catch {
    # An edition without BitLocker, or a server without the BitLocker feature, has no such class.
    Write-Output ('Result: BitLocker is not available on this computer (this edition has none, or the feature is not installed), so the system volume {0} is NOT protected.' -f $systemDrive)
    exit 1
}

$rows = New-Object System.Collections.Generic.List[object]
$system = $null
$unlettered = 0
foreach ($volume in @($volumes | Sort-Object -Property DriveLetter)) {
    $letter = [string]$volume.DriveLetter
    $protection = ConvertTo-Code $volume.ProtectionStatus
    $conversion = Invoke-VolumeMethod $volume 'GetConversionStatus'
    $status = if ($null -ne $conversion) { ConvertTo-Code $conversion.ConversionStatus } else { ConvertTo-Code $volume.ConversionStatus }
    # A volume without a drive letter (the recovery partition, for one) is only worth a row when it is encrypted.
    if (-not $letter -and $status -eq 0) {
        $unlettered++
        continue
    }
    $kinds = @()
    $ids = Invoke-VolumeMethod $volume 'GetKeyProtectors' @{ KeyProtectorType = [uint32]0 }
    if ($null -ne $ids) {
        foreach ($id in @($ids.VolumeKeyProtectorID)) {
            $type = Invoke-VolumeMethod $volume 'GetKeyProtectorType' @{ VolumeKeyProtectorID = [string]$id }
            $number = if ($null -ne $type) { ConvertTo-Code $type.KeyProtectorType } else { 0 }
            $kind = if ($protectorNames.ContainsKey($number)) { $protectorNames[$number] } else { 'other' }
            $kinds += $kind
        }
    }
    $kinds = @($kinds | Sort-Object -Unique)
    $method = ConvertTo-Code $volume.EncryptionMethod
    $volumeKind = ConvertTo-Code $volume.VolumeType
    $percent = if ($null -ne $conversion) { ConvertTo-Code $conversion.EncryptionPercentage } else { -1 }
    $row = [pscustomobject]@{
        Volume           = if ($letter) { $letter } else { '(no letter)' }
        Kind             = if ($letter -eq $systemDrive) { 'system' } elseif ($kindNames.ContainsKey($volumeKind)) { $kindNames[$volumeKind] } else { 'data' }
        Status           = if ($protection -eq 2) { 'locked' } elseif ($conversionNames.ContainsKey($status)) { $conversionNames[$status] } else { 'unknown' }
        Protection       = switch ($protection) { 1 { 'on' } 2 { 'locked' } default { 'OFF' } }
        'Encrypted %'    = if ($percent -ge 0) { $percent } else { '?' }
        Method           = if ($methodNames.ContainsKey($method)) { $methodNames[$method] } elseif ($method -lt 0) { 'unknown' } else { 'method {0}' -f $method }
        'Key protectors' = if ($kinds.Count -gt 0) { $kinds -join ', ' } elseif ($protection -eq 2) { 'not read' } else { 'none' }
    }
    $rows.Add($row)
    if ($letter -eq $systemDrive) { $system = [pscustomobject]@{ Row = $row; Protection = $protection; Status = $status; Kinds = $kinds } }
}

Write-Output '== BitLocker =='
if ($rows.Count -eq 0) {
    Write-Output 'Windows lists no volume that BitLocker could protect.'
} else {
    Write-Table $rows
}
if ($unlettered -eq 1) {
    Write-Output '1 volume without a drive letter is not encrypted and not listed.'
} elseif ($unlettered -gt 1) {
    Write-Output ('{0} volumes without a drive letter are not encrypted and not listed.' -f $unlettered)
}
Write-Output ''

# The security chip, which says why BitLocker may not be on: without one it needs a password or a key at each start.
$tpm = Get-CimInstance -Namespace 'root/CIMV2/Security/MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $tpm) {
    Write-Output 'TPM: none that Windows can use.'
} else {
    $ready = if ($tpm.IsEnabled_InitialValue -and $tpm.IsActivated_InitialValue) { 'on and ready' } else { 'present, but not switched on' }
    Write-Output ('TPM: {0}, version {1}.' -f $ready, ([string]$tpm.SpecVersion).Split(',')[0].Trim())
}
Write-Output ''

$others = @($rows | Where-Object { $_.Kind -ne 'system' -and $_.Protection -eq 'OFF' } | ForEach-Object { $_.Volume })
$also = if ($others.Count -gt 0) { ' Other volumes without protection: {0}.' -f ($others -join ', ') } else { '' }
if ($null -eq $system) {
    Write-Output ('Result: Windows does not list the system volume {0} as a volume BitLocker can protect, so it is NOT protected.{1}' -f $systemDrive, $also)
    exit 1
}
if ($system.Protection -eq 1) {
    $recovery = if ($system.Kinds -contains 'recovery password') { '' } else { ' It has no recovery password.' }
    Write-Output ('Result: BitLocker protects the system volume {0} ({1}, {2}; key protectors: {3}).{4}{5}' -f $systemDrive, $system.Row.Status, $system.Row.Method, $system.Row.'Key protectors', $recovery, $also)
    exit 0
}
$why = if ($system.Protection -eq 2) {
    'it is locked, so its state cannot be read'
} elseif ($system.Status -eq 0) {
    'it is not encrypted'
} else {
    'it is {0}, but protection is off (suspended, or never switched on), so its key lies unprotected on the disk' -f $system.Row.Status
}
Write-Output ('Result: the system volume {0} is NOT protected by BitLocker: {1}.{2}' -f $systemDrive, $why, $also)
exit 1
