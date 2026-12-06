# feat/winmod-run-files (WP-M2, files)

Base: `origin/feat/winmod-linux-native` at 70cccdda (WP-M1 first commit). Migration prefix 99930.

## Built

Agent (`agent/jobs`, `agent/client`):
- `inputs.go`: support files (`JobPayload.Files`) are checked against their SHA-256 and written beside the script;
  large inputs (`JobPayload.Inputs`) are fetched chunk by chunk (1 MiB, each retried alone, no retry on
  `run_not_found` or `file_invalid`) into `inputs/<name>.part`, size and SHA-256 checked, then renamed. A changed or
  missing input fails the run before the script starts, and leaves nothing behind. Names, counts and sizes are
  bounded (16 files of 256 KiB, 8 inputs of 64 MiB); reserved names (`script*`, `files`, `inputs`) are refused.
- `exec.go`: every script run gets `EASYRMM_JOB_FILES` (and `EASYRMM_JOB_INPUTS` when it has inputs). When the
  script ends with success, the files left in `files/` are uploaded by the existing signed-chunk uploader before the
  result; a file that cannot be sent fails the run (a script that failed sends nothing). The run folder, with the
  inputs, is removed as before.
- `Accepts()` on Windows and Linux now lists `job.files.script` and `job.inputs`.
- `client.DownloadInputChunk`: signed `GET /api/agent/v1/jobs/{run}/inputs/{name}?index=n`.

Server:
- Migration `99930_job_run_files.sql`: `job_run_files` and `job_run_file_chunks` (direction `in` or `out`, 1 MiB
  rows, 64 MiB per file, RLS for the system scope only). They count against the same deployment limit as the event
  log's files (`usedFileBytes`, used by `StageFile` and `FilesUsage`) and are swept by `purgeFiles`. Rows go with
  their job or run (cascade).
- `jobs/runfiles.go`: `StageFile` dispatches a winmod run's upload to `stageScriptFile` (hunk in
  `eventlog_files.go`; event-log behaviour unchanged). At most 8 files a run. Readers: `RunFiles`, `OpenRunFile`
  (streams chunk by chunk, no connection held), `DeleteRunFiles`. Inputs: `StoreJobInput(ctx, tx, owner, name, r)`
  (call it in the transaction that makes the job), `JobInputs(ctx, tx, job)`, `DeleteJobInputs`, and `InputChunk`,
  which serves only the run's own device while the run is `sent` or `running`.
- `agentapi`: the inputs route.
- No route serves these files to a console user, and nothing logs their bytes or names a secret. Plain secrets are
  not stored here; a backup holds whatever its script made (the CA backup zip is password protected by C1).

## For WP-M1 (shared files I did not touch)

- `jobs/delivery.go` / `winmod.go`: at delivery, set `p.Inputs` from `JobInputs(ctx, tx, jobID)` and `p.Files` from
  `Action.Files` (with SHA-256), only for an agent that lists `job.inputs` / `job.files.script`. The signed-size
  estimate in `signedSize` should count them.
- Call `DeleteJobInputs` when a run settles (inputs also expire after `InputKeep`, 6 h, and with the job).
- No new `agentproto` symbol was needed; the route path is a literal on both sides, like the other run routes.

## Proven

- Unit and Linux `Execute` tests (`inputs_test.go`, `inputs_unix_test.go`): 64 MiB input (65 chunk requests,
  byte-equal), changed input refused with nothing left, retry rules, name/size/count refusals, support files,
  script with inputs, support file and two output files, failed upload fails the run, failed script sends nothing.
- PostgreSQL integration (`runfiles_integration_test.go`): 3 MiB+ file kept whole and read back; changed file
  refused with its chunks removed; other device, undelivered run, non-module run, ninth file, bad name, full store
  refused; 64 MiB input reaches only its own run while open (other device, other run, other name, bad index
  refused; gone after the run ends); sweep removes expired rows. Event-log file suites rerun.
- `GOOS=windows go vet ./agent/...` clean. Not run: Windows CI round trip, no real Windows machine (dispatch it on
  the pushed branch).

## Decided in review

- Only winmod runs may hand files back; the winmod action need not declare it.
- Inputs are keyed by job, not run, so they can be stored in the job's own creating transaction.
- A script that ended in success but could not send its files is failed (C2 would otherwise see "success" without
  a backup).

## Not done

- Delivery wiring and settle cleanup (WP-M1's files, above).
- Windows CI round trip; Windows-specific file ACLs on the run folder (it lives under the agent's work root, as
  before).
