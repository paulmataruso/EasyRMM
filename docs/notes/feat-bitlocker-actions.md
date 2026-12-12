# feat/bitlocker-actions: BitLocker and LUKS actions, fleet encryption report

Base: origin/main at a1281a41. Migration prefix `99970` (`99970_bitlocker_report.sql`). ADR: an amendment to ADR-0081 (no new number).

## What was built

* Agent (`agent/escrow/change.go`, `agentproto/native.go`): native handlers `bitlocker.suspend|resume|decrypt|recovery|backup`. Windows
  manager methods `SetProtection` (DisableKeyProtectors/EnableKeyProtectors), `Decrypt`, `BackupToAD`
  (BackupRecoveryInformationToActiveDirectory), `BackupToEntra` (powershell BackupToAAD-BitLockerKeyProtector with two checked
  arguments). Enable's escrow step became `addEscrowedPassword`, shared with `recovery`. Reader now also reports method,
  protection and protector types (best effort).
* Server: catalog entries (permission `device.bitlocker.manage`, destructive: typed name and step-up; `recovery` also `NeedsEscrow`);
  `keystore.EncryptionReport`, `EncryptionHistory`, `RequestRotation`; routes `GET /encryption/report|history`,
  `POST /devices/{id}/escrow/rotate`; history table and report columns (migration 99970); old record superseded when a
  replaced protector is gone; history pruned after a year.
* Console: Encryption tab (organization, site, group), Manage dialog on the device's Disk recovery keys card, Suspended badge.

## Departures

* LUKS "escrow" has no new action: it stays automatic per organization (slice 3) and the report shows why a volume is not escrowed.
  Rotation on request is built for both kinds. A rotation request starts at the agent's next report (within the hour), not at once;
  BitLocker's immediate way is the `replace` mode.
* Entra backup runs PowerShell (no WMI method exists); AD DS backup is WMI.
* `Win32_EncryptableVolume.Decrypt`, `DisableKeyProtectors(DisableCount)` and `BackupRecoveryInformationToActiveDirectory` are written from
  Microsoft's documentation; HV2 has no BitLocker feature installed, so their parameter names could not be read there. Unverified until a real run.
* No Playwright spec; vitest covers the tab and dialog (the pages are tabs of existing pages).

## What the real-machine proof must show

On a Windows computer with a TPM and a domain-joined one, and a Linux VM with LUKS and a TPM2 token:

1. Suspend for 1 restart: `manage-bde -status` shows protection off, the report shows Suspended, after the restart it is on. Resume.
2. Replace: a new numerical password appears, the keystore verifies it before the old one is deleted; read it (step-up) and unlock a test volume with it. Add keeps both.
3. Decrypt a test volume (not the system disk): status goes to decrypting, then the volume leaves the report with a history line.
4. Backup to AD DS: the key is readable in the computer object (`Get-ADObject -Filter 'objectClass -eq "msFVE-RecoveryInformation"'`). Entra: the key is in the device's record. Neither shows the key in a job result, an audit row or a log. Refusals on a workgroup computer say `not_joined`.
5. Rotation on request on LUKS and on BitLocker: new slot or password verified, then the old one removed; the last slot is never removed.
6. Every action wrote an audit row, and refused without the step-up.
