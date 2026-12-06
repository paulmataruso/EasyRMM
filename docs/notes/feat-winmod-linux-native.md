# feat/winmod-linux-native (WP-M1, framework)

Base: `origin/int/owner1205` merged with `origin/int/hyperv` at 9a60410f (no conflicts: the overlap in `jobs/`,
`winmod`, `tenancy` and `app.go` merged cleanly and both suites stayed green). WP-M2 (`feat/winmod-run-files`,
dc218fb9) is merged in too.

## Built

- `internal/agentproto`: caps `native.linux_ssh.v1`, `job.files.script`, `job.inputs`; native name `linux.ssh`;
  `JobPayload.Files` and `Inputs` (omitempty, signed; only to an agent that lists the capability).
- `winmod.Action`: `Platform`, `Requires`, `SealsCredential`, `OfferedWithoutRole`, `Files`, `Inputs`, plus S2a's
  `Change` and `Prepare` (`winmod/change.go`, taken verbatim); `_credentialKey` is server-only (the "_" rule: a caller
  that sends one gets 422 `reserved_parameter`, tested on the live path).
- `modules`: `LinuxSSH` is a non-role module with platform `linux` (`PlatformOf`); `Service.OfferedWithoutRole` skips only
  the role check (toggle, view permission and Windows platform still apply).
- `jobs/winmod.go`: platform and `Requires` for the target check, `job.files.script` / `job.inputs` added to the job's
  required capabilities, support files pinned by hash in the job record and put in the payload at delivery,
  large inputs read from `JobInputs` at delivery, both counted in `signedSize` (`inputSlots`), `DeleteJobInputs` when
  the run has a result. S2a's `prepareWinmod` and `CredentialKeys` (key id, org, public key) inject `_credentialKey`
  after the step-up. The device-change gate runs for every winmod action through `gateChange`.
- `KindLinuxSSH`; migration `99920_linux_ssh_module.sql` adds `linux_ssh` to the module and job-kind constraints
  (S2a's copies in 99940 can go).
- Keep, revert-now and status jobs of a change carry `NativeJob.ChangeControl`: no Hyper-V hold keeps them back.

## How the two locks join (changes and Hyper-V operations)

Records: `device_changes` (armed or reverting; one per device by a partial unique index) and `hyperv_operations`
(`settled_at IS NULL`, host or peer). Lock: the per-host advisory lock `hyperv:<device>` of `lockHost`.

- Operation open forbids a change: `Service.ChangeBlocker` is registered with `changes.AddBlocker`; it takes `lockHost`
  first, then reads the open operations.
- Armed change forbids an operation: operation and file-deleting actions are registered writes of kind `winmod`; the
  jobs gate refuses them early and `checkStart` asks `changes.Gate` again after `lockHost` (`SetChangeGate`).
- Not gated: control actions, reads, and a change's own keep, revert and status jobs.
- Code: `server/internal/hyperv/changejoin.go`; wiring in `app.go`.

## Decided in review

- A Linux action on a Windows computer (and the reverse) is 422 "not a Linux/Windows device", as every wrong-OS winmod
  request already is (`targets`). The 404 form is what the module's own page endpoints answer (`Offered`: not found), so
  the console never offers the action on the wrong platform; its API error text is shown as for any refused action.
- The gate refuses registered writes only, so no existing action changes behaviour.

## Tests

Integration: `changes/hyperv_join_integration_test.go`; `jobs/winmod_linux_integration_test.go` (platform, capability),
`winmod_linux2_integration_test.go` (`_credentialKey` 422 and injection, support files), `winmod_inputs_integration_test.go`
(inputs at delivery, signed size, deleted at settle); `modules/platform_integration_test.go` (platform, `OfferedWithoutRole`
on a Windows Server). Unit: `jobs/hyperv_hold_changecontrol_test.go`. Lint fixes for the hyperv branch's findings and
two unused constants in WP-M2's `runfiles.go`.

## Not done

Nothing of WP-M1's list. The console page that would use the new module is S3a's.
