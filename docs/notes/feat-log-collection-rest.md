# ADR-0060 slices 4 and 5 (branch `feat/log-collection-rest`)

## For the changelog

* **Configure logging** (slice 4). New `agent/logconfig`: on Windows it raises
  the audit policy (a table of 30 subcategories by GUID), sets
  `SCENoApplyLegacyAuditPolicy`, command lines in process events, script block
  logging and log sizes; on Linux it makes the journal persistent, installs
  auditd where missing and writes `60-easyrmm-logs.rules` generated for the
  computer (loaded with `augenrules --load`, counts checked per key, removed if
  short). Values are only raised, owners win, every change is recorded in
  `logging.json` and put back on undo or uninstall.
* Four agent settings (ADR-0058 catalog, platform to device scope):
  `logs.configure`, `logs.collect`, `logs.command_lines`,
  `logs.domain_controllers`. Nothing is configured or collected until the
  server sends a value. Turning `logs.collect` on installs the Linux collector's
  unit and starts the uploader; off removes the unit and deletes the spool.
* **Default filters and more sources** (slice 5): System, Application,
  PowerShell 7, Sysmon, RDP and WMI channels (optional ones only where they
  exist), `linux.system` (errors up), `linux.av`, `linux.audit` filtered by
  EasyRMM's keys and the listed record types. The collector now drops what a
  source's filter drops; before, everything in the journal and the channels
  was collected. The journal source `linux.journal` is now `linux.system`.
* Docs: `docs/operations/log-collection.md`; ADR-0060 status and slice 4
  amendment.
* Tests that used `logs.collect` as a stand-in for an unknown settings key now
  use `logs.future`.

## Proven, and where

Only in unit tests against a scripted computer (fake `auditpol`, `reg`,
`wevtutil`, `auditctl`, `augenrules`, a temp root for Linux files). Nothing
ran on a real Windows or Linux computer: no Windows test machine existed. The
audit subcategory GUIDs were written from Microsoft's documentation and must be
checked on a Windows machine (`auditpol /list /subcategory:* /v`). Go gates:
see the report.

## Not done

* Slice 4: ADR-0054's ownership reader (W1; Group Policy results are not read:
  a domain member's audit policy is check only, local policy and registry
  policies are read); the PowerShell logs' readers and the collector's channel
  access (need the Windows collector service, which does not exist: the
  Windows collector still has no install path, `logs.collect` does nothing on
  Windows unless a spool exists); `setup.sh --no-collect-logs` and
  `EASYRMM_LOGS_INITIAL`; the console's install card and a status view of what
  Configure logging did (it is in the device's agent log); H2's auditd marker;
  Group Policy trigger for a re-run (it re-checks hourly).
* Slice 5: custom sources and `logs.sources`; counts while collection is off;
  `linux.file` (the collector's user cannot read `auth.log` or `secure`; needs
  a descriptor from the agent as for auditd); Windows 1102 and System 104 stay
  in the filters but their detection belongs to `feat/event-viewer-rest`.
* Slices 6 to 10 (forwarding, organizations, detections, the Logs page,
  organizations' own destinations) not started. Before slice 8, merge
  `origin/feat/event-viewer-rest` and fold its `logdetect` worker and
  `log_detections` table into the evaluator, as the coordinator asked.
