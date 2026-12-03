# feat-gpo-editing: Group Policy editing, ADR-0083 slice 2 (registry editor)

## Changelog lines
- Group Policy: edit registry-based settings from the console. In a GPO's Settings, "Registry policies and preferences" lists the
  values under a key (computer or user) and sets, changes or returns to Not Configured a registry policy, and sets or removes a
  registry preference. Written only by Microsoft's `Set-GPRegistryValue`, `Remove-GPRegistryValue`, `Set-GPPrefRegistryValue`
  and `Remove-GPPrefRegistryValue`. Each change keeps a backup of the GPO, refuses if the GPO changed since it was read, asks
  for a reason and a second factor, goes to a second administrator for a Default policy or a GPO linked at the domain root,
  the Domain Controllers OU or a site, and puts the setting's before and after in the audit log.
- New actions `group_policy.reg_list`, `reg_set`, `reg_remove`, `pref_set`, `pref_remove`. No new permission and no migration.

## Implementation-status rows
- ADR-0083 slice 2, registry editor (policies and preferences by key): built; guards, approval, backups and audit tested against
  real PostgreSQL; scripts never run on a domain.
- ADR-0083 slice 2, not built: the ADMX/ADML engine and catalogue, the `Registry.pol` reader, search by setting name, the settings
  diff, "computers and users affected", modeling (RSoP).
- ADR-0083 slices 3 to 7: not built.

## Changed for everyone
- `src/lib.txt` of the module grew, so all 28 Group Policy scripts have a new SHA-256 in `pins.go` (the library is part of every
  script). Their behaviour is unchanged.

## What was proven, and where
- Go (no database): catalogue lint (permission, step-up, reason, pins), parameter validation including hostile values (hive and
  scope, key depth, bad characters, type and value, every type's bounds), the Default-policy guard for the four changes, sample
  results decoded strictly. `go test ./server/internal/winmod/grouppolicy/`.
- Go with PostgreSQL (`-tags integration`): Technician can list but not change, Read-Only cannot list, a GPO never read needs
  approval, a Default policy needs its name then approval, a recorded result puts the backup in `gpo_backups` and the diff in the
  audit row.
- Web (vitest): the checks, listing a key, changing a DWord with the versions sent, a preference with its action, no buttons
  for `gpo.view` only.
- Real controller (`ad-certserver`, read-only): `Get-GPO` and `Get-GPOReport` work with `-Server`/`-Domain` over WinRM NTLM.
  `Get-GPRegistryValue` could not be shown: over that channel the controller cannot read SYSVOL (a second hop), so every GPO
  reports SYSVOL version 0 and the cmdlet fails with 0x80070043. The agent runs as SYSTEM on the controller, where that does not
  apply. Nothing was created, changed, linked, imported or deleted there.

## Not proven (needs a test domain, in a test OU)
- Every `reg_*` and `pref_*` script. Open facts: the cast of a DWord above 2147483647 and a QWord by `Set-GPRegistryValue`;
  whether `-Disable` takes `-ValueName`; the exact property names of `Get-GPRegistryValue` and `Get-GPPrefRegistryValue`
  (read defensively); the error `Get-GPRegistryValue` throws for a missing value (read as empty on 0x80070002 and 0x80070003).

## Not done (listed in the order of the ADR)
- Slice 2 rest: ADMX engine over the central store (the controller's PolicyDefinitions is about 4 MB of ADMX and 3 MB of ADML, so
  it needs a chunked read from the controller), catalogue cache by hash, `Registry.pol` reader, search, diff, affected
  counts, modeling.
- Slice 3 Security Settings and scripts (backup, edit the copy, `Import-GPO`; first proof a hand-edited backup imports).
- Slice 4 firewall (NetSecurity GPO session). Slice 5 Preferences XML and item-level targeting. Slice 6 the long tail.
  Slice 7 the local policy editor.
