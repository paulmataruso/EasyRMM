# feat/office-odt-upload (WP-O6)

Base: `origin/main` with `origin/feat/office-lifecycle` (O5, e38ad59f) merged.

## What it does
- An operator uploads Microsoft's ODT as a private `.exe` flagged "Office Deployment Tool" (same upload route and store as private packages; migration 96600 adds `software_catalog.office_odt`, a CHECK that it is a private exe, and a unique index: one per organization).
- An Office job carries it to each computer as a job input (`job_run_files`, direction `in`, the WP-M2 mechanism), one copy per device named `odt-<12 hex of device id>.exe`. The agent fetches it into `EASYRMM_JOB_INPUTS`.
- `office.ps1`: `Get-OdtSetup` tries Microsoft's download; on failure, with an upload present, it uses the upload; with `odtSource: "uploaded"` it skips the download and needs only `officecdn.microsoft.com`. Both paths go through `Expand-OdtExe`: Authenticode on the exe BEFORE it runs, then on `setup.exe`, then the version floor.
- Wizard: the choice appears on the review step only when a chosen computer's organization has an uploaded tool; disabled when only some do.

## Departures from the plan
- The plan row says "used when the device cannot reach Microsoft". It is also a choice ("use the uploaded tool"), as the brief asked, via `office.Request.ODTSource` (O0's contract file, edited here).
- The ODT is stored by the job as inputs, not downloaded by the agent from the private package route: a script cannot make the agent's signed package request, and no agent change is wanted. Cost: one stored copy (about 4 MB) per computer per job, kept for the job's wait (`JobInputOwner.Keep`, new) and deleted when that computer's run ends (`DeleteDeviceInputs`, new; `dropInputsOfRun` now covers software jobs and deletes per device).
- Limit: 64 MiB for the ODT (the input limit), not 500 MB.
- A computer whose agent lacks `job.inputs` gets no copy; with "use the uploaded tool" the job is refused naming it. In the default mode the job does not require the capability.
- If the input expires or cannot be fetched, the agent fails the run before the script starts, even if Microsoft's download would have worked. Inputs are kept for the job's whole wait to limit this.
- The Authenticode check cannot be run on the server (Linux); only the device checks it. The server checks MZ, size and the recorded SHA-256.
- A flagged ODT cannot be installed as a program (`createPrivate` refuses it).
- Saved catalog entries and policies may carry `odtSource`; not restricted by the unattended rule.

## Tests
- Server: `office` (ODTSource), `software` (meta check; integration upload store, one per org, disabled, DB CHECK), `jobs` integration `TestOfficeODTUpload` (per-device inputs, chunks, audit, deletion, capability, uploaded mode, private-install refusal).
- Script: Linux-safe cases in `office_script_test.go`; `office_odt_windows_test.go` (Windows only): unsigned, Windows-signed and tampered uploads are refused in both modes before anything runs; "uploaded" never tries the download.
- Web: wizard shows the choice only with an uploaded tool and sends `odtSource`; upload dialog flag.

## Not verified
- A real Microsoft-signed ODT passing through the upload path on a device (needs the vCenter proof).
- Agent fetch of the input on a real Windows agent.
