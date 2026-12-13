# feat/hyperv-settings: WP-SET, VM settings, integration services and metering

Branch `feat/hyperv-settings` from `int/hyperv-w1` (d448f9ac). ADR-0099 amended under "WP-SET". No migration, no job kind, no operation kind,
no new permission, no new ADR number. Touched only: `winmod/hyperv/settings/`, `web/.../hyperv/settings/`, `cases/settings.ps1`,
`jobs/winmod_hyperv_settings_integration_test.go`, the two docs, plus one line of another package's test (below).

## Built

Nine actions, all single Hyper-V calls (no operation, runner or opId), found by `vmId`, `Guard: GuardNotClustered`, results `hvlib.Changed`
with `old` and `new` as text, `AuditFromResult: ["old","new"]`, drops `vm_list vm_get tasks`.

| Action | Tier | Perm | Timeout | Wait | Fields |
|---|---|---|---|---|---|
| `vm_set_general` | 2 | manage | 120 | 5 m | `newName notes autoStartAction autoStartDelay autoStopAction checkpointType autoCheckpoints` |
| `vm_set_processor` | 2 | manage | 120 | 5 m | `count reserve maximum weight compatibility nested` |
| `vm_set_memory` | 2 | manage | 120 | 5 m | `dynamic startupMb minimumMb maximumMb buffer priority` |
| `vm_set_firmware` | 2 | manage | 120 | 5 m | `secureBoot template bootOrder` |
| `vm_tpm_enable` | 2 | manage | 120 | 5 m | |
| `vm_tpm_disable` | 3 | destroy | 120 | 2 m | |
| `vm_upgrade_version` | 3 | destroy | 300 | 2 m | |
| `vm_integration_set` | 2 | manage | 60 | 5 m | `serviceId` (GUID), `enabled` |
| `vm_metering_set` | 1 | manage | 60 | 5 m | `mode`: enable, disable, reset |

Web: a "Settings" view (`view=settings`, `hyperv.view`) and a "Settings" menu entry (row menu, right-click menu, detail header); cards General,
Processor, Memory, Firmware and security (with the TPM and version buttons), Integration services, Metering, then `SETTINGS_CARDS`.
`liveRules.ts` is the ADR-0099 section 5.3 table, one entry per field, with a table test.

## Departures from the brief

1. **Memory in MiB** (`startupMb` and so on), not bytes: the framework's whole numbers are 32 bits.
2. **`bootOrder` is a list of positions** of the current order ("1,0,2"). Boot entries are devices with no stable name.
3. **TPM on and off, and the version upgrade, assert the VM is off in the script** instead of trying Hyper-V and mapping the error (a key protector
   is made first, and an upgrade is irreversible). The others try, and 32775 (read by number, on the exception or one inside it) becomes
   `vm_must_be_off`; for a field that is off only, a `Virtualization*` exception on a running VM is taken the same way (the fallback is exercised on
   the runner, see "Open").
4. **Two location settings** (`-SnapshotFileLocation`, `-SmartPagingFilePath`) are not built, as the brief's "Later" says. `liveRules` has no
   entry for them.
5. **New refusal codes:** `memory_rule`, `vm_incomplete`, `already_latest`, `has_checkpoints`, `metering_off`.
6. **Automatic checkpoints:** `vm_get` does not report it, so the card offers "Leave as it is / Take them / Do not take them".
7. **`access/vmaccess.test.tsx`** (another package's test) counted the last six entries of the whole VM registry; it now finds them by their first
   key, because every package adds entries after them.
8. **Renaming** refuses a name another VM has (case-insensitive) with `exists`, although Hyper-V itself allows duplicates (the brief says `exists`).

## Gates run here

* `go test -cover ./server/internal/winmod/hyperv/...` all green; `settings` at 100 percent (floor 85). `gen.sh --check` (the package test) green.
* `GOOS=windows go vet` and `go test -c` of the package (the `settings_windows_test.go`).
* Integration test against a throwaway Postgres: tiers, 403, typed name, step-up, waits, clustered guard, drops, audit of `old` and `new`.
* Web: `tsc --noEmit`, vitest of `hyperv/` (182 tests; `settings` 36).
* The PowerShell cases (`cases/settings.ps1`) run on the Windows CI only: see the run IDs in the report.

## Open (to read from the first Windows CI run)

* Whether real Hyper-V answers a change of a running VM with 32775 or only with a `Virtualization*` exception. The cases print each outcome
  ("... while running: allowed / refused") for the off-only fields; tighten them to the facts once seen.

## Proof sheet (the proof runner fills Seen)

Run on a real Windows Server host with Hyper-V and at least one running guest, never on the owner's production guests.

| Id | Steps | Expected | Seen |
|---|---|---|---|
| P-W1 | Running guest: raise the dynamic memory maximum; change the weight and reserve of the processor; turn the notes and name; then with WP-N change a VLAN, with WP-ST attach a SCSI disk and change the DVD | each saves at once, the guest keeps running, the Settings view shows the new value after a refresh | |
| P-W2 | Running guest: open Settings | the processor count, Secure Boot, template, boot order, TPM and version buttons and the automatic stop action are disabled with "Turn the VM off to change this" | |
| P-W2b | Ask the API directly (as the test user) for `vm_set_processor` `count` on the running guest | refused `vm_must_be_off`, nothing changed (`Get-VMProcessor` count the same) | |
| P-W2c | Turn the guest off, change the count, Secure Boot, boot order; turn on the TPM, then off; upgrade the version of an old guest | each saves; `Get-VM*` shows it; TPM off and the upgrade need the second factor | |
| P-W3 | Windows guest running with static memory: change the static memory | either it saves and the guest sees the new size, or it is refused with `vm_must_be_off`; record which | |
| P-W4 | Turn the Time Synchronization service off, then on, on a running guest; turn metering on, reset, off | `Get-VMIntegrationService` agrees each time; reset while off says "Turn it on first" | |
| P-W5 | Audit search for `winmod.hyperv.vm_set_memory.result` after P-W1 | the row holds `old` and `new` as text of the values before and after | |
| P-W6 | Clustered guest (if there is one) | every action refused `clustered_vm`; nothing changed | |
