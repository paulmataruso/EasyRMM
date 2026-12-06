# feat/winmod-linux-native (WP-M1, framework)

Base: `origin/int/owner1205` merged with `origin/int/hyperv` at 9a60410f (merge 6aee2c2d, no conflicts: the
overlap in `jobs/`, `winmod`, `tenancy` and `app.go` merged cleanly and both test suites stayed green).

## Built (first framework commit)

- `internal/agentproto`: capabilities `native.linux_ssh.v1`, `job.files.script`, `job.inputs`; the native name
  `linux.ssh`; `JobPayload.Files` and `JobPayload.Inputs` (omitempty, covered by the signature; sent only to an agent
  that lists the capability). The agent side is WP-M2.
- `winmod.Action`: `Platform`, `Requires`, `SealsCredential`, `OfferedWithoutRole`, `Files`, `Inputs`;
  `ParamCredentialKey` (`_credentialKey`), refused from a caller by the existing "_" rule (422 `reserved_parameter`).
- `jobs/winmod.go`: `Platform` replaces the shell's platform for the target check; `Requires` is added to the job's
  required agent capabilities; the device-change gate runs for every winmod action (`KindWinmod`, action name).
  It only refuses actions a module registered with `changes.RegisterWrites`, so existing modules behave as before.
- Keep, revert-now and status jobs of a change set `NativeJob.ChangeControl`; `heldByHyperV` returns false for them.

## How the two locks join (changes and Hyper-V operations)

Records: `device_changes` (armed or reverting; at most one per device by a partial unique index) and
`hyperv_operations` (`settled_at IS NULL`, as host or peer). Lock: the Hyper-V per-host advisory lock `lockHost`
(`hyperv:<device>`), taken in the job's transaction.

- Operation open forbids a change: `Service.ChangeBlocker` is registered with `changes.AddBlocker`. It takes
  `lockHost` first, then reads open operations (host or peer). A change opening at the same time waits for an
  operation that is starting, and sees its record.
- Armed change forbids an operation: operation and file-deleting actions are registered as gated writes of kind
  `winmod`; the jobs gate refuses them early, and `checkStart` asks the same `changes.Gate` again after `lockHost`
  (`SetChangeGate`), so a change that committed first is always seen.
- Not gated: the control actions (op_resume, op_rollback, op_close, hold_release, job_cancel), reads, and the
  change's own keep, revert-now and status jobs, which are never held by a Hyper-V hold either.
- Wiring: `app.go` (after `d.HyperV`). Code: `server/internal/hyperv/changejoin.go`.

## Tests

Integration `changes/hyperv_join_integration_test.go` (blocker both ways); unit
`jobs/hyperv_hold_changecontrol_test.go`. Existing changes, jobs, hyperv and winmod suites rerun green.

## Not done yet (later WP-M1 commits)

`modules.go`/`roles.go` platform for non-role modules, `Quick` rule check, migration `99920_linux_ssh_module.sql`,
the `Files`/`Inputs` handling in the job builder (delivery side waits for WP-M2), tests for Linux 404 on Windows,
capability required, 422 on a sent `_credentialKey`, and `OfferedWithoutRole` on a Windows Server.
The "decided in review" choice: gating applies to registered writes only, so no existing action changes.
