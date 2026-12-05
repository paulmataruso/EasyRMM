# WP-F: framework fields (Invalidates, Wait, Quick)

Branch `feat/winmod-invalidates-wait`, from `origin/main`. No migration.

## What changed

- `winmod.Action` gains three fields:
  - `Invalidates []string`: on a `Changes` action, the actions of the same module whose snapshots a successful run
    drops. Empty keeps today's rule (drop all of the module's snapshots of the device).
  - `Wait time.Duration`: how long a queued job may wait. Zero is the default (30 minutes). At most `winmod.MaxWait`.
    A job with a secret is still cut to `winmod.SecretWait` (10 minutes).
  - `Quick bool`: puts a native action on the agent's quick lane. Only native, only `Timeout <= winmod.QuickTimeout` (30).
- `NewCatalog` checks: Wait range, Quick rules, `Invalidates` only on `Changes` actions, and every `Invalidates` name is
  an action of the same module (checked after all actions are in, so order does not matter).
- `jobs/winmod.go`: `keepSnapshot` deletes only `action = ANY(Invalidates)`; `ttl` comes from `Wait`; `lane` is quick
  for `Quick`.

## Where the plan and the code disagreed (code wins)

The plan says the agent already picks the lane from the payload. It does for builtin jobs only. A native winmod job
never carried a lane: `jobs/delivery.go` set `Lane` only when the executor was builtin, and
`agentproto.VerifyJob` refused any script or native payload with a lane. So two small edits outside the listed files
were needed for `Quick` to do anything:

- `server/internal/jobs/delivery.go`: a native job gets its stored lane.
- `internal/agentproto/jobs.go`: a native payload may carry `Lane == "quick"` with a timeout of at most `QuickSeconds`
  (60). Script payloads still may not carry a lane. The lane is inside the signed payload.

An agent that is older than this change would refuse a native job with a lane as malformed; only Hyper-V's console
actions will use `Quick`, and WP1 must require a build that has this (the integrator decides the capability gate).

## Proven

- Unit (`go test`): catalog checks (`winmod/framework_test.go`), the native-lane payload rule
  (`agentproto/native_lane_test.go`).
- Integration, real PostgreSQL (`jobs/winmod_framework_integration_test.go`): a change with `Invalidates` keeps the
  other snapshots; without it all are dropped; `Wait` sets the run's expiry (15 s, default 30 min, secret cut to
  10 min) and an expired run is not sent; a `Quick` native job is delivered with `Lane == quick`; a Secret parameter
  reaches the native job's params at delivery.
- All existing winmod and jobs tests stay green.

## Decided in review

- Max Wait is the framework's 30 minutes (plan section 3).
- `Invalidates` on a non-`Changes` action is refused at catalog build (it would do nothing).

## Not done

- No Hyper-V actions use the fields yet (WP1). No Windows CI needed: no PowerShell changed.
- The agent worker already routes `Lane == quick` to the quick slots; not re-tested on a real agent here.
