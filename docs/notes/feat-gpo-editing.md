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
- Group Policy Security Settings, audit policy and scripts: under a GPO's Settings, typed editors for account, lockout and Kerberos policy,
  user rights, 28 security options, restricted groups, service startup, registry and file permissions, the 60 advanced audit subcategories,
  and startup, shutdown, logon and logoff scripts (the text of a script kept in the GPO is shown in full in the review). Made the way
  Microsoft's baselines are applied: back up the GPO, change the files in the copy, import the copy (`Backup-GPO`, `Import-GPO`); EasyRMM
  never writes SYSVOL. A change shows the lines it changes, keeps a backup, refuses if the GPO or a file moved since it was read, puts back
  the status and WMI filter if the import changed them, reads the GPO back and says whether the domain kept the change as written. New
  actions `backup_read`, `edit_stage`, `backup_edit`; new table `gpo_edit_plans` (migration `92002`).
- Group Policy firewall: under a GPO's Settings, Firewall lists the rules and the three profiles and adds, changes and removes a rule and
  changes a profile, through Microsoft's NetSecurity GPO session (`Open-NetGPO`, `New-`/`Set-`/`Remove-NetFirewallRule`,
  `Set-NetFirewallProfile`, `Save-NetGPO`). New actions `fw_list`, `fw_rule_set`, `fw_rule_remove`, `fw_profile_set`; no migration.
- Group Policy Preferences: under a GPO's Settings, Preferences lists the items of each preference file with their action and item-level
  targeting and disables, enables, copies, reorders, removes and changes them (name, properties, targeting filters), through the backup, edit
  and import path. A new item is a copy of an existing one (so its class identifiers are Microsoft's); a kind with no file in the GPO is
  started in the Group Policy Management Console. No password is ever written; an item with a stored password cannot be changed or copied.
  Backup area `preferences`; no new action, no migration.
- Group Policy settings view: every area outside the editable ones says whether it is read-only for good (Software Installation, wired and
  wireless network, IP security, Public Key, Network List Manager, Remote Installation, Internet Explorer Maintenance) or has a supported way
  that is not built (QoS, Name Resolution Policy, AppLocker, Folder Redirection). The report's extension carries a new `note`.
- Local policy editor: a "Local policy" tab on a Windows computer's page that is not a domain controller shows the computer's own Security
  Settings (read with `secedit /export`) and changes them with `secedit /configure` from an INF of only the settings to set, on a computer not
  joined to a domain; below it, the computer's own administrative templates with the state of its local policy files (read only). New actions
  `local_status`, `local_pol_read`, `local_secedit_read`, `local_secedit_apply`; the template pages work on any Windows computer.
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
- ADR-0083 slice 3 (Security Settings, audit policy, scripts; `server/internal/secedit`; the generic backup, edit, import path with plan, gate,
  verification and approval binding): built. `backup_read` and `backup_edit` never run on a domain (they write there); everything else tested.
- ADR-0083 slice 4 (firewall through the NetSecurity GPO session): built; scripts never run on a domain; the import fallback is not built.
- ADR-0083 slice 5 (Preferences XML and item-level targeting, `server/internal/gpp`): built for items in existing files; never run on a domain.
  Narrowing recorded in ADR amendment 23: no new item kind and no new file (the class identifiers are not invented).
- ADR-0083 slice 6 (the long tail): classification only (`LongTail`); the test-domain check was not run and nothing left read-only (ADR
  amendments 27 to 29).
- ADR-0083 slice 7 (local policy editor): Security Settings through secedit and a read-only view of the computer's templates and policy files;
  local registry-based policy is not changed (COM layout unverified, amendment 30); the export is not kept as a backup (amendment 32).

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
- The template fixtures are synthetic (see "Finished 2026-12-03" below); no Microsoft file is copied.

## Slice 3: proven and not proven
- Proven: the INF, CSV and script-list engine (byte-for-byte round trip, typed edits, hostile values), the payload build (manifest, base hashes,
  deletes, BOM for non-ASCII scripts), the server flow against PostgreSQL (read, model, plan, pieces, gate refusing an unplanned or altered
  edit, a plan of one GPO on another, a Default policy, a Technician; audit row with the diff and the verdict), the web flow (plan, pieces, edit),
  the AST check and the helper checks (85) in PowerShell 7.
- Not proven: `backup_read` and `backup_edit` on a domain; whether `Import-GPO` registers a file that was not in the backup (a GPO with no
  `GptTmpl.inf`); that the normalized comparison matches what the import writes; that status and WMI filter survive an import as the script
  expects; the exact layout `DomainSysvol\GPO\Machine\...` of a backup (the script stops with `backup_layout` if it differs).
- The audit subcategory table is the real one from `ad-certserver` (`auditpol /list /subcategory:* /r`).

## Slice 4: proven and not proven
- Proven: parameter patterns and the port-with-protocol rule, the gates (Technician, a GPO never read, a Default policy), audit and backup against
  PostgreSQL, the row building on stand-in objects in PowerShell 7, the AST check, the web flow (list, add with validation, remove).
- Not proven: every firewall script on a domain controller (see ADR-0083 amendment 21 for the open facts).

## Slice 5: proven and not proven
- Proven: the XML tree round-trips a file byte for byte; item list, update, remove, duplicate (class identifiers kept), move, filters, the
  refusals (password attributes, an item with a stored password, bad names and values, past the cap), the payload build and the model, the web
  flow. The sample file is written from the specification, not recorded from a domain.
- Not proven: any of it on a domain; the `changed` stamp format; that the import applies an edited preference file.

## Slice 6: proven and not proven
- Proven: the classification table on names, and that the console shows the note. Not proven: any area's behaviour on import or by a command;
  the real reports of the owner's domain list only Registry and Security.

## Slice 7: proven and not proven
- Proven on a real controller (read-only): `local_status` and `local_pol_read` ran unchanged under Windows PowerShell 5.1; the recorded
  `Registry.pol` of that computer (354 bytes, Edge policy keys) parses with the slice 2 reader. Proven by tests: the delta INF and its
  check (sections, keys, values, hostile input), the job's check, the plan against an export, the gate (Technician, hash, domain-joined,
  Read-Only, another organization), the audit row, the web flow (change through a plan, read-only on a joined computer).
- Not proven: `local_secedit_read` and `local_secedit_apply` on a computer (they write a temporary export); that a delta INF sets only
  what it names.

## Not done
- Every change script on a Windows computer that is not a production controller: the new ones are `local_policy_apply` and the firewall import
  route; the rest are listed below. The Win11 test VM is deleted, so nothing ran on a real Windows computer this round except the read-only scripts
  on `ad-certserver`.
- The first run on a test domain for every change script (slices 2 to 5), and the long-tail check of slice 6.
- Not run on a real domain: `pol_read`, `policy_apply`, `gpo_affected`, `modeling`, `backup_read`, `backup_edit`, the firewall scripts.

## Finished 2026-12-03 (ADR-0083 amendments 35 to 39)

Changelog lines:
- Group Policy: the firewall can be saved by a backup-and-import route (Rules by import) when the usual NetSecurity session fails on a domain.
- Group Policy: new preference items and files can be made (Drive Maps, Printers, Files, Folders, Environment Variables, Ini Files, Shortcuts,
  Network Shares, Services, Local Users and Groups, Data Sources, Devices, Registry, Applications), with the class identifiers and file paths of
  Microsoft's MS-GPPREF.
- Group Policy: a computer outside a domain can have its registry-based local policy changed from the Local policy tab.
- Group Policy: the Local policy tab shows what applies to the computer (the GPOs, why one did not apply, the template settings in effect), read with
  gpresult on the computer itself.
- Fixed: the Group Policy "affected computers" count failed on a real domain controller when listing sites over WinRM.
- The test fixtures for administrative templates are synthetic files; no Microsoft file is copied.

Proven where:
- Real controller `ad-certserver` (read-only, WinRM NTLM, Windows PowerShell 5.1): the cause of the `gpo_affected` failure (`Forest.Sites` is null on a network
  logon; serverless LDAP to the configuration partition fails; `GetSOM` refuses a site path), the fix (nine link targets, the site's links read), and
  `rsop_read` under strict mode (its output is the test's sample). gpresult wrote and removed one temporary file; nothing in AD, DNS, the CA or a GPO changed.
- Tests: the firewall rule codec and edit (token round trip, refusals), the preference kinds and the add and create flow, the local policy action and its
  audit row (PostgreSQL), the AST check (251 scripts), the 102 helper checks in PowerShell 7 (including the local operations on a stand-in key), the C#
  of the COM interface compiled with the .NET SDK, web flows for each.

Not proven (needs a Windows computer or a test domain):
- `local_policy_apply`: that the `IGroupPolicyObject` calls work, that `GetRegistryKey`'s key takes `**del.` markers, that `Save` writes `Registry.pol`.
- The firewall import route and new preference files on a domain: that `Import-GPO` keeps an edited `Registry.pol` rule list, and registers a preference
  file that was not in the backup (otherwise the GPO must be saved once in GPMC).
- Group Policy `rsop_read` for a workstation (only a controller was read); the user scope is not read at all.

## Fixes from the rc.13 real-domain test (2026-12-03)
- Changelog: Group Policy `status`, `gpo_list` and `link_tree` no longer fail with "Value does not fall within the expected range" on a
  real domain: every script reads a site through the one helper `Get-SomObject` (sites container `GetSite`; `GetSOM` only for a domain or OU).
- Changelog: `reg_list` on a key a GPO does not hold returns an empty list (Get-GPRegistryValue raises ArgumentException 0x80070057 with
  parameter `keyPath`; an unknown GPO raises the same HRESULT with parameter `Guid` and stays "not found"). Also fixes the before-state of `reg_set`.
- Changelog: a Windows server whose print spooler runs is reported as `print_server`, so the print module works on a fresh print server.
  The first "Rescan" now shows the role: the agent sends its fresh read in the next heartbeat (within seconds) instead of an interval later.
- Changelog: DHCP `status` `authorized` is read from AD's list (`Get-DhcpServerInDC`), not `IsAuthorized`; null when the list cannot be read.
- Proven where: the GetSitesContainer call, the keyPath/Guid split and the DHCP check on `easyrmm-test.lab` read-only. The scripts as a
  whole were not re-run through the server; unit tests check the script text and the role rules.
- Not done: the print rule cannot tell a server with the Print-Services feature from one with the spooler only; no marker was found to test.
