# feat-gpo-editing: Group Policy editing, ADR-0083 slices 2 to 7

## Changelog lines
- Group Policy: edit registry-based settings from the console. In a GPO's Settings, "Registry policies and preferences" lists the
  values under a key (computer or user) and sets, changes or returns to Not Configured a registry policy, and sets or removes a
  registry preference. Written only by Microsoft's `Set-GPRegistryValue`, `Remove-GPRegistryValue`, `Set-GPPrefRegistryValue`
  and `Remove-GPPrefRegistryValue`. Each change keeps a backup of the GPO, refuses if the GPO changed since it was read, asks
  for a reason and a second factor, goes to a second administrator for a Default policy or a GPO linked at the domain root,
  the Domain Controllers OU or a site, and puts the setting's before and after in the audit log.
- Group Policy administrative templates: every setting as the Group Policy Management Editor shows it (categories, search by name,
  explanation or registry path, Computer or User, "configured only"), with its state in the GPO, edited as Not configured, Enabled
  with its options or Disabled. The templates are the controller's own files (the domain's central store when there is one), copied
  to the server in pieces by the console and only read; third-party templates in the central store appear after a reload with no release.
  A change shows the registry operations it means, then runs as one change with a backup, a version check, a reason, a second factor and
  the approval rules. Settings no template describes are listed apart and edited by key.
- Group Policy: "Compare with now" on a backup lists what differs in registry policy (named by template); a GPO's Details says how many
  computers and users it reaches; a Modeling tab lists which GPOs would apply to a computer and user placed in containers.
- New actions `group_policy.reg_list`, `reg_set`, `reg_remove`, `pref_set`, `pref_remove`, `admx_manifest`, `admx_fetch`, `pol_read`,
  `policy_apply`, `gpo_affected`, `modeling`. New tables `gpo_admx_files`, `gpo_admx_manifest`, `gpo_admx_syncs`, `gpo_admx_partial`
  (migration `92001`). No new permission.

## Implementation-status rows
- ADR-0083 slice 2 (registry editor; ADMX/ADML engine `server/internal/admx`; chunked copy of PolicyDefinitions; catalogue cache by
  hash; Registry.pol reader; search; settings diff; affected counts; modeling): built. Template-copy scripts proven on a real controller
  (read-only); change paths proven by tests with recorded outputs only. RSoP of a real computer: not built (ADR-0076 forbids a script to
  take a computer name from a request; amendment 12).
- ADR-0083 slices 3 to 7: see below.

## Changed for everyone
- `src/lib.txt` of the module grew, so every Group Policy script has a new SHA-256 in `pins.go` (the library is part of every script).
  Their behaviour is unchanged.

## What was proven, and where
- Go (no database): the engine on three real template files and a synthetic one for lists, multi-text, booleans and enabled/disabled
  lists; `Registry.pol` round trip and damaged files; plan and state agree; search; diff; operation validation with hostile inputs;
  catalogue lint; the real recorded outputs decode strictly and a 1.7 MB file reassembles from its two real parts to its hash.
- Go with PostgreSQL (`-tags integration`): listing, fetch, parts, tampered hash, out-of-order part, vanished file, status, catalogue
  cache, permissions and organization isolation, state from a read, extra settings, plan, `policy_apply` through the gates (Technician
  refused, Default policy needs approval, audit row), diff against a stored backup.
- Web (vitest): the copy loop, a stopped copy, search, editor to review to change, view-only user, modeling and affected counts.
- PowerShell: the AST check passes (213 scripts, run in PowerShell 7 in a container); the helper checks pass (75).
- Real controller (`ad-certserver`, read-only, Windows PowerShell 5.1): `admx_manifest` and `admx_fetch` ran unchanged (448 files, a
  file in two parts). Earlier: `Get-GPO` and `Get-GPOReport` work over WinRM NTLM; `Get-GPRegistryValue` could not be shown (a second hop).
  Nothing was created, changed, linked, imported or deleted there.

## Not proven (needs a test domain, in a test OU)
- Every script that changes a GPO, `pol_read` (needs `Backup-GPO`), `gpo_affected` and `modeling`. Open facts: the cast of a DWord above
  2147483647 and a QWord by `Set-GPRegistryValue`; whether `-Disable` takes `-ValueName` and, with none, writes the "delete all values"
  marker; whether `Remove-GPRegistryValue` of a key removes its values; the exact property names of `Get-GPRegistryValue`; the GPMC
  modeling members (`PlanningComputerSOM`, `PlanningUserSOM`, `GenerateReportToFile`) and the report's element names.
- The fixtures in `server/internal/admx/testdata/PolicyDefinitions` are unmodified copies of three Windows Server 2025 template files
  (Windows, W32Time, AutoPlay and their en-US language files). Remove them and the tests that read them if their licence is a concern.

## Not done
- Slices 3 to 7 (below, updated as they are built).
