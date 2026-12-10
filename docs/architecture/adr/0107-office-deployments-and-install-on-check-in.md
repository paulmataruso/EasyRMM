# ADR-0107: Office deployments and install on check-in

* Status: Built on `feat/office-module`, not yet released. The number is the next free on `main` (0106); the integrator
  resolves a clash.
* Asked for by the owner (2026-12-07 and 2026-12-10): a New Deployment flow for Office with a scope, a licence and a package,
  an install button per device or scope, "why would I need a domain and a file server to deploy ODT", manual install by
  default with a switch for new computers, and "a list of software to install when the agent checks in, we will use our built
  in software repo". The rest is decided in review.
* Builds on: ADR-0028 (software policies), ADR-0105 (Office install), ADR-0092 (private packages), ADR-0053 (`addrpolicy`).

## Decisions

* **D1** An Office deployment is an object: a name, a scope (organization, site or device group), an Office choice (the
  ADR-0105 request, always unattended and with the licence terms accepted), a source of the files and a switch "install on new
  computers". One install path: Install now and the check-in engine both make the ADR-0105 Office software job, so the device
  script, its pre-checks and the audit entries are unchanged. Catalog Office packages and their policies keep working.
* **D2** "From EasyRMM" is a copy of the Click-to-Run files on the server, staged on the computer by its agent. An HTTP
  `SourcePath` is not documented for installs (only `UpdatePath` may be HTTP), so the agent fetches the files through its
  signed channel into its own folder and the Office Deployment Tool installs from that local folder with
  `AllowCdnFallback="TRUE"`. No share, domain or customer server is needed. The file layout was read from
  `officecdn.microsoft.com` on 2026-12-10; a file the CDN does not have is skipped and the tool reads it from Microsoft.
  The signed job carries each file's size and SHA-256 (recorded by the server when it downloaded the file), and the tool's own
  hash checks in Microsoft's manifests apply on top. The server keeps at most 40 GB, checks the disk before downloading,
  shares files of one build between language sets, resumes a broken download and drops what nobody asked for in 30 days.
  This reverses the 2026-12-07 research's "no cache on the server": the owner chose it on 2026-12-10, and a hosted server's
  uplink cost is the operator's to weigh against the per-computer 2 to 5 GB from Microsoft.
* **D3** Install on check-in extends the policy engine rather than adding a second one. A software policy gets
  `auto_install`; an Office deployment has the same switch. When a computer's inventory arrives, the engine evaluates, for that
  computer, the install policies and Office deployments that cover it and makes a job for each that it lacks.
* **D4** Inheritance is "the most specific scope that names it decides" (group over site over organization), per package; for
  Office, the most specific scope that has a deployment decides. An entry switched off at a site or group is the opt-out.
  Resolution is a pure function used by both the engine and the console's list.
* **D5** No loop. Per computer and entry the engine keeps attempts and the next time it may try (1, 6, 24, 48, 72 hours),
  stops at 5 tries until an operator presses Install now or Apply, never starts a second job while one is open, treats a
  succeeded run of a package the inventory cannot show (winget, Chocolatey, private installers) as done, leaves a refused Office
  computer blocked until new inventory, and runs at most 5 installs of a site at once. A sweep every 15 minutes retries
  computers whose wait has ended.
* **D6** Authorization and audit. Creating, changing, deleting, installing and previewing need `software.manage` on the
  scope (as policies do). The engine's jobs are made by the server as the actor `auto-install`, each with a
  `software.autoinstall` audit entry naming the entry, scope, try and job. No secret exists in a deployment: a KMS client key is
  Microsoft's published one and the MAK mode of the 2026-12-07 research is not built (it needs the winmod sealed-secret path).

## Consequences

* The Office tab has Deployments above the saved packages; Policies has an Installs-on-check-in view for an organization, a
  site or a group.
* New agent capability `office.payload.v1`; an older agent is not sent a "From EasyRMM" install.
* New tables `office_deployments`, `office_payloads`, `auto_install_state` and the column `software_policies.auto_install`
  (migration `99700_office_deployments.sql`, renumbered by the integrator).
