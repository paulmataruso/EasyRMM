# ADR-0060 slices 4 to 7 and 10 (branch `feat/log-collection-rest`)

Several items under "Not done" below (the Windows install card, priority sources, the storage
share, cap, floor and ballast, orphaned logs and `log_purges`, ADR-0053's organization policy)
were built afterwards on `feat/log-detections`: see `docs/notes/feat-log-detections.md`.

## For the changelog

### Slice 4, first builder

* **Configure logging**: new `agent/logconfig`. On Windows it raises the audit
  policy (a table of 30 subcategories by GUID), sets `SCENoApplyLegacyAuditPolicy`,
  command lines in process events, script block logging and log sizes; on Linux
  it makes the journal persistent, installs auditd where missing and writes
  `60-easyrmm-logs.rules` generated for the computer. Values are only raised,
  owners win, every change is recorded in `logging.json` and put back on undo.
* Four agent settings: `logs.configure`, `logs.collect`, `logs.command_lines`,
  `logs.domain_controllers`. Nothing is configured or collected until the server
  sends a value.
* Slice 5, first part: System, Application, PowerShell 7, Sysmon, RDP and WMI
  channels, `linux.system`, `linux.av`, `linux.audit`, default filters applied by
  the collector. The journal source `linux.journal` is now `linux.system`.

### This builder

* **The audit GUIDs** were checked against MS-GPAC 2.2.1.2: all 30 match (cited in
  `agent/logconfig/windows.go`).
* **Ownership reader** (ADR-0054's W1, `internal/winpolicy`) is run by Configure
  logging (`PowerShellOwnerReader`): owner, none or cannot tell, per audit
  subcategory, registry value and channel access list. A domain member's audit
  policy no owner holds is now set; where the reader cannot run, it is check only
  as before.
* **Collector channel access** and **PowerShell log readers**
  (`agent/logconfig/access.go`): the collector's service SID (derived, checked
  against TrustedInstaller's) gets read in each collected channel's list without
  any group; the two PowerShell Operational logs and the classic log's `CustomSD`
  lose other readers' read right. Lists recorded and put back on undo; a list
  Group Policy holds is never changed and the console says to add the SID.
* **Console and setup**: the logging switches show as On/Off checkboxes on every
  Agent settings page; `setup.sh --no-collect-logs` / `--no-configure-logging`
  write `EASYRMM_LOGS_INITIAL`, applied once by the server
  (`agentsettings.ApplyLogsInitial`, audited); no flag is the only way.
* **auditd marker** (`agent/logconfig/auditmarker.go`): Configure logging writes
  hardening's marker form (`name/version/time` tokens) and removes those packages
  as the last one out, also when hardening installed auditd.
* **`logs.sources`** (slice 5): a document-valued agent setting
  (`agentproto.LogSources`, `ParseLogSources`), tuned built-in sources, up to ten
  custom sources (Windows channel, systemd unit or syslog identifier), extra
  sensitive fields. Server catalog gained document keys (`Key.JSON`); the agent
  hands the value to the collector through the spool (`sources.json`).
  `linux.file`: `auth.log`/`secure` passed by descriptor, only where the journal
  keeps nothing. Console: a JSON editor on the Agent settings pages.
* **Slice 6, forwarding**: `syslog_destinations` (migration `94701`) replaces
  `audit_forwarding`; list/create/change/delete/test API under
  `/api/v1/syslog-destinations` (the old routes are retired); the console's
  Syslog destinations page. Device logs are forwarded per destination in storing
  order up to the store's horizon (`tx_id` on blocks, store migration `94702`),
  positions with the store's identity, gaps shown and audited, 15 minutes of
  failure raises a notice and `logs.forwarding_failing`/`recovered`.
* **Slice 7, organizations**: `log_settings` (migration `94703`), retention
  7 to 365 days (30 default), forward-only mode, device and organization daily
  limits, API and Settings > Log settings with per-organization usage; blocks go
  into `d7`..`d365` or `forward`; device purge (API, store function, a button on
  the device's Collected logs tab; audited `logs.purged`).
* **Slice 10, organizations' own destinations**: org-owned destinations (Logs tab
  of the organization), device logs of that organization only, private addresses
  wait for a super administrator's approval.
* Docs: ADR-0060 amendments; `docs/operations/log-collection.md`,
  `audit-forwarding.md`, `database.md`.

## Proven, and where

* Unit tests: `agent/logconfig` (ownership answers, channel access SDDL edits and
  undo, marker forms), `agent/logcollect` (policy, custom sources, syslog lines,
  journal check), `agent/settings`, `internal/agentproto`, `server/agentsettings`,
  `server/auditfwd` (messages, guard).
* Integration (a real PostgreSQL 18.6): `agentsettings` (the initial switches),
  `auditfwd` (the old audit forwarding tests ported to the list, device log
  forwarding against a fake store: order, horizon, filters, sensitive fields,
  reset, gap, failing alert and recovery, owners' visibility, approval, limits),
  `logstore` (classes by policy, forward class hidden from reads, organization
  quota, walking order below the horizon, oldest, events between, purge, usage),
  `app` (syslog destinations API with an organization, log settings API),
  database down/up migration tests.
* Web: `agentsettings`, `settings/forwarding`, `devices/collectedLogs` tests.
* **Nothing ran on a real Windows or Linux computer**: no Windows test machine
  existed (the Win11 VM was deleted). The reader, the channel access lists and
  the PowerShell lists are proven against a scripted computer only; SDDL editing
  and the service SID derivation are pure and unit tested. The forwarder was
  proven against an in-memory store with the real main database, and the store's
  walking queries against a real PostgreSQL, but not with concurrent ingest
  transactions holding the horizon back, and not against a real syslog
  collector other than the tests' own TCP listener.
* The store's quota test (256 MiB `repeat()`) killed the local test database
  once on this loaded machine; it was skipped locally and runs in CI.

## Not done

* Slice 4: the install card of the Windows install page, a status view of what
  Configure logging did, Group Policy's trigger for a re-run; the Windows collector
  service itself (slice 3), which the channel access is for.
* Slice 5: priority sources (accepted, no effect); the counts while collection is
  off (need the collector running while `logs.collect` is off and a status
  endpoint).
* Slice 6: the bundle test's syslog receiver; the store-side copy of positions and
  the era counter (replaced by the identity check described in the ADR
  amendment); keeping a deleted destination's position seven days; the evaluator's
  position (slice 8).
* Slice 7: storage share per organization, the cap, the floor, ballast, orphaned
  logs and `log_purges` from delete triggers, the move dialog's purge offer,
  forwarded-and-passed deletion of the forward class (it expires at seven days).
* Slice 10: the bundle test's namespace receiver; ADR-0053's organization policy
  is not built, so public addresses are open to every organization's
  administrators.
* The migrations are numbered `94701`, `94702` (log store's own directory) and
  `94703` for the orchestrator to renumber.
