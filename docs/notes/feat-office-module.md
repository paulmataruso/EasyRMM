# feat/office-module: notes

Branch `feat/office-module`, from `origin/main` (rc.35, 44d8ed2d). Migration prefix 99700 (`99700_office_deployments.sql`). ADR-0107 (next free on main; the integrator resolves a clash). Operator guide: `docs/operations/software.md`, "Office deployments, and installing on check-in".

## What is built

* **Office deployment object** (`software/office_deploy.go`, `office_deployments`): name, scope (organization, site, group), the ADR-0105 request, source, "install on new computers", enabled. API under `/api/v1/software/office/deployments` (list, create, get, update, delete, devices, install, prepare). Saved choices are forced unattended (no close apps, no remove old) with the licence terms accepted; the KMS client key (published GVLK) is shown, never typed.
* **Install now**, per scope or per chosen computers: one Office software job as the caller; clears the engine's memory of those computers.
* **From EasyRMM source**: `officepayload` package (download from the CDN once per channel, build, bitness and language set; resume; size and SHA-256; disk cap 40 GB and free-space guard; 30-day prune; shared files between language sets), the agent route `GET /api/agent/v1/office/payload/{id}?file=&offset=`, the agent wrapper `agent/jobs/office_payload.go` (stage into a run folder, verify against the signed manifest, hand the folder to the script as `sourcePath`), capability `office.payload.v1`, and `SourcePath` plus `AllowCdnFallback` in the script's configuration. The job is refused with the download's progress while the files are not ready.
* **Install on check-in** (`software/autoinstall.go`): `inventory.Service.OnRecorded` queues the computer; the engine evaluates its install policies (`software_policies.auto_install`, including the older catalog Office entries) and automatic Office deployments; inheritance, back-off, per-site limit, audit (`software.autoinstall`); a 15 minute sweep for due retries. `GET /api/v1/software/autoinstall` lists what a scope installs, inherits and opts out of.
* **Console**: Office tab has Deployments (list, wizard in a new deployment mode, Install now dialog, payload progress, "Try again"); Policies has "Install on check-in" in the dialog and an "Installs on check-in" view with an organization, site and group selector.

## Verified from primary sources (the "verify" facts)

* **HTTP `SourcePath`**: not documented for installs (Learn's ODT configuration options, read on 2026-12-07 by the research; HTTP only for `UpdatePath`). So the design stages a local folder.
* **CDN file layout**, read from `officecdn.microsoft.com` on 2026-12-10 with HEAD and GET: `Office/Data/v64.cab`, `v64_<build>.cab`, `<build>/i640.cab`, `s640.cab`, `stream.x64.x-none.dat` (2.9 GB), `stream.x64.<culture>.dat` (0.35 GB for en-us) and, for 44 of 95 languages, `i64<lcid>.cab` and `s64<lcid>.cab`. The cabs are LZX, so the server does not read them: the build comes from the release feed. All 95 cultures have a stream file.
* Not verified: what `setup.exe /download` writes for Visio or Project, for proofing tools, or for 32-bit (names derived by the same rule). `AllowCdnFallback` covers any file the copy lacks.

## Departures from the spec and the research

* **No MAK.** Licence modes are sign-in, KMS (GVLK automatic, host and port optional) and, via KMS with no host, DNS discovery. A MAK needs the winmod sealed-secret path (research D4/D8); building it was left out of this branch, so there is no key to store, no step-up and no secret in any table. The spec's "step-up for licence keys" has nothing to guard yet.
* The research's D1 (revisions, targets, per-device deployment table, reconciler with `queued/installing/activating`) and `office.status`/`office.activate` winmod actions are not built. The deployment is a saved choice plus the existing job path; per-device state is derived (inventory, job runs) plus `auto_install_state`.
* "Replaces the Office wizard, catalog entries and policies" (research D2) is not done: they keep working, and the engine handles old Office catalog entries too.
* Jobs are made by the system actor `auto-install` for the check-in engine, not as a person (no stored owner whose permission is re-checked); each install is audited with the policy or deployment that caused it.
* No Playwright spec: no new page (the Office tab and Policies tab gained sections), and the repo has no software e2e to extend.

## Gates run

Go: unit and integration tests of `software`, `office`, `officepayload`, `jobs` (Office), `agentapi`, `inventory`, `softwareapi`, `agent/jobs`; `GOOS=windows go vet ./agent/...`; web `tsc` and vitest for `src/pages/software`. Coverage floor added for `officepayload` (70, measured 76.7). Pending at the time of writing: CI runs (see the report).

## What a real-machine proof must show

1. On a Windows computer with an agent of this build: a deployment *From EasyRMM* shows the download, then "ready"; **Install now** installs Office LTSC 2024 (or Microsoft 365) from the staged folder with no traffic to `officecdn.microsoft.com` for the payload (check `setup.exe`'s log and the firewall), the staged folder is gone afterwards, and the server's `office-payload` folder holds the files with the recorded sizes.
2. The same with the files cut half way (server restart, network cut): the next try resumes.
3. A file in the staged folder altered by hand before the install: the job fails on the hash; a file removed: the Office Deployment Tool falls back to Microsoft.
4. **Install automatically on new computers** on an organization deployment: enroll a new Windows computer (or clear its Office) and watch one install job appear at the first inventory, the audit entry `software.autoinstall`, no second job at the next check-in, a failed install waiting an hour, and a group-level deployment with the switch off stopping it.
5. A policy with **Install on check-in** for a Chocolatey or apt package on a new computer, and the site opt-out.
6. Whether Visio and Project payloads installed from the staged folder, and 32-bit, find all their files (fallback to Microsoft counts as a finding).
