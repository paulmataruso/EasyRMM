<#
.SYNOPSIS
Shows the firmware's security state: UEFI or legacy BIOS, Secure Boot, the TPM, and virtualization-based security.

.DESCRIPTION
EasyRMM built-in script win.hardware.firmware-security. Read-only.
It reads no secret: of the TPM only whether it is there, its state, version and maker.
Exit code 0 always, unless Windows cannot be asked at all.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Pair {
    param([string]$Name, $Value)
    Write-Output ('{0,-18} {1}' -f ($Name + ':'), $Value)
}

function Format-YesNo {
    param($Value)
    if ($null -eq $Value) { return 'not reported' }
    if ($Value) { 'yes' } else { 'no' }
}

# --- Firmware: UEFI or legacy BIOS. Windows puts the answer in its environment. Where it is missing, an answer to the
#     Secure Boot question below still tells that the computer has UEFI.
$firmware = 'not reported'
switch ("$env:firmware_type") {
    'UEFI' { $firmware = 'UEFI' }
    'Legacy' { $firmware = 'legacy BIOS' }
}

# --- Secure Boot
$secureBoot = 'not reported'
if ($firmware -eq 'legacy BIOS') {
    $secureBoot = 'not available (legacy BIOS)'
} else {
    try {
        $secureBoot = if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'on' } else { 'off' }
    } catch [System.PlatformNotSupportedException] {
        $secureBoot = 'not supported by this firmware'
    } catch {
        # Without the command, the state Windows recorded when it started.
        $state = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -ErrorAction SilentlyContinue
        if ($null -ne $state -and $null -ne $state.UEFISecureBootEnabled) {
            $secureBoot = if ($state.UEFISecureBootEnabled -eq 1) { 'on' } else { 'off' }
        }
    }
}
# A computer that answers the Secure Boot question at all has UEFI.
if ($firmware -eq 'not reported' -and ($secureBoot -eq 'on' -or $secureBoot -eq 'off')) { $firmware = 'UEFI' }

$bios = @(Get-CimInstance -ClassName Win32_BIOS -ErrorAction SilentlyContinue)
Write-Output '== Firmware =='
Write-Pair 'Type' $firmware
if ($bios.Count -gt 0) {
    Write-Pair 'Maker' $(if ("$($bios[0].Manufacturer)".Trim() -ne '') { "$($bios[0].Manufacturer)".Trim() } else { 'not reported' })
    Write-Pair 'Version' $(if ("$($bios[0].SMBIOSBIOSVersion)".Trim() -ne '') { "$($bios[0].SMBIOSBIOSVersion)".Trim() } else { 'not reported' })
    Write-Pair 'Date' $(if ($null -ne $bios[0].ReleaseDate) { $bios[0].ReleaseDate.ToString('yyyy-MM-dd') } else { 'not reported' })
}
Write-Pair 'Secure Boot' $secureBoot
Write-Output ''

# --- TPM
$tpmMakers = @{
    AMD = 'AMD'; ATML = 'Atmel'; BRCM = 'Broadcom'; CSCO = 'Cisco'; GOOG = 'Google'; HPE = 'HPE'; IBM = 'IBM, a software TPM'; IFX = 'Infineon'
    INTC = 'Intel'; LEN = 'Lenovo'; MSFT = 'Microsoft'; NSM = 'National Semiconductor'; NTC = 'Nuvoton'; NTZ = 'Nationz'; QCOM = 'Qualcomm'
    ROCC = 'Rockchip'; SMSC = 'SMSC'; SNS = 'Sinosun'; STM = 'STMicroelectronics'; TXN = 'Texas Instruments'; VMW = 'VMware'; WEC = 'Winbond'
}
$tpm = $null
try {
    $tpm = @(Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop) | Select-Object -First 1
} catch {
    $tpm = $null
}
$tpmSummary = 'no TPM'
Write-Output '== TPM =='
if ($null -eq $tpm) {
    Write-Pair 'Present' 'no (none is fitted, or it is turned off in the firmware setup)'
} else {
    $specification = ("$($tpm.SpecVersion)" -split ',')[0].Trim()
    if ($specification -notmatch '^\d+(\.\d+)?$') { $specification = 'not reported' }
    $makerCode = ("$($tpm.ManufacturerIdTxt)" -replace '[^\x21-\x7e]', '').Trim()
    $maker = if ($tpmMakers.ContainsKey($makerCode)) { '{0} ({1})' -f $tpmMakers[$makerCode], $makerCode } elseif ($makerCode -ne '') { $makerCode } else { 'not reported' }
    $ready = $null
    try {
        $ready = [bool](Invoke-CimMethod -InputObject $tpm -MethodName IsReady -ErrorAction Stop).IsReady
    } catch {
        # Older Windows: ready is enabled, activated and owned.
        $ready = [bool]($tpm.IsEnabled_InitialValue -and $tpm.IsActivated_InitialValue -and $tpm.IsOwned_InitialValue)
    }
    Write-Pair 'Present' 'yes'
    Write-Pair 'Specification' $specification
    Write-Pair 'Maker' $maker
    Write-Pair 'Firmware version' $(if ("$($tpm.ManufacturerVersion)".Trim() -ne '') { "$($tpm.ManufacturerVersion)".Trim() } else { 'not reported' })
    Write-Pair 'Enabled' (Format-YesNo $tpm.IsEnabled_InitialValue)
    Write-Pair 'Activated' (Format-YesNo $tpm.IsActivated_InitialValue)
    Write-Pair 'Owned' (Format-YesNo $tpm.IsOwned_InitialValue)
    Write-Pair 'Ready for use' (Format-YesNo $ready)
    $tpmSummary = 'TPM {0}, {1}' -f $specification, $(if ($ready) { 'ready' } else { 'not ready' })
}
Write-Output ''

# --- Virtualization-based security. Status: 0 not turned on, 1 turned on and not running, 2 running.
$serviceNames = @{
    1 = 'Credential Guard'; 2 = 'memory integrity (HVCI)'; 3 = 'System Guard Secure Launch'; 4 = 'SMM firmware measurement'
    5 = 'kernel-mode hardware-enforced stack protection'; 6 = 'kernel-mode hardware-enforced stack protection (audit)'
    7 = 'hypervisor-enforced paging translation'
}
$guard = $null
try {
    $guard = @(Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop) | Select-Object -First 1
} catch {
    $guard = $null
}
$vbs = 'not reported'
Write-Output '== Virtualization-based security =='
if ($null -eq $guard) {
    Write-Pair 'State' 'not reported (this Windows does not say)'
} else {
    $vbs = switch ([int]$guard.VirtualizationBasedSecurityStatus) { 0 { 'not turned on' } 1 { 'turned on, but not running' } 2 { 'running' } default { 'not reported' } }
    $running = @($guard.SecurityServicesRunning | Where-Object { $_ } | ForEach-Object {
            if ($serviceNames.ContainsKey([int]$_)) { $serviceNames[[int]$_] } else { 'service {0}' -f $_ }
        })
    Write-Pair 'State' $vbs
    Write-Pair 'Running in it' $(if ($running.Count -gt 0) { $running -join ', ' } else { 'nothing' })
}
Write-Output ''

$firmwareText = if ($firmware -eq 'not reported') { 'firmware type not reported' } else { $firmware }
Write-Output ('Result: {0}; Secure Boot {1}; {2}; virtualization-based security {3}.' -f $firmwareText, $secureBoot, $tpmSummary, $vbs)
exit 0
