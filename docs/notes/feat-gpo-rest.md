# feat/gpo-rest: the rest of ADR-0083 (final wave, P4)

## Changelog lines

- Group Policy: preference items of Scheduled Tasks, Folder Options, Power Options, Internet Settings, Network Options, Start Menu and Regional Options can be changed in a file the GPO has, with an editor for nested elements (a task's triggers and actions).
- Group Policy: Name Resolution Policy Table rules and connection security (IPsec) rules of a GPO can be listed, added, changed and removed from the Network policy tab.
- Group Policy: a GPO's delegation can be changed (add, change, remove a permission); SYSTEM, Domain Admins and Enterprise Admins keep full control, and a change that leaves nobody able to edit or read the GPO is refused.
- Group Policy: AppLocker rules (path, publisher, hash), Microsoft's default rules and the enforcement mode of each collection can be edited; a change that would block a whole collection is refused.
- Group Policy: Folder Redirection can be changed in a GPO that already has a redirection file.
- Fixed: every Group Policy edit through a backup and import (`backup_edit`) failed under strict mode because the script read a property the plan leaves out when false.
- Group Policy: EasyRMM no longer offers to make the first preference file of a type or the first redirection of a GPO; the import it uses ignores such a file. The console says to make the first one in the Group Policy Management Console.

## Implementation-status rows

- ADR-0083 amendments 40 to 44: **run on the test domain against a throwaway GPO** (2026-12-04). Proven: name resolution, connection security, AppLocker (all actions), editing an existing preference file through the backup and import path (and a client applied it after `gpupdate /force`), version bumps. Not proven: Folder Redirection import (no GPO has an `fdeploy1.ini`), the nested-XML preference types on a real GPO, delegation refusals on an existing domain principal.
- Not built: Policy-based QoS (the NetQos GPO store fails on the test controller), bulk modeling, the Control Panel preference type.

## Proven where

- Test domain (controller 172.16.0.73, Win11 172.16.0.74): see ADR-0083 amendment 44. Both throwaway GPOs were unlinked and deleted, the Win11 computer refreshed, its registry value removed, and nothing of the proof was left (no link, no GPO, no SYSVOL folder, no temp or staging folder of the proof).
- Go tests: nested preference trees (the specification's examples), item creation, refusals; a file the GPO lacks is refused; Folder Redirection reading the specification's example and editing it (encoding, unknown lines and flag bits kept, refusals); parameter patterns, safeguards and gates of every new action; the scripts' safeguards; the `&` path checks. Web: vitest for the nested editor, Network policy, delegation, Folder redirection, AppLocker and the preference dialogs.
- `check-winmod-ast.ps1`'s rules and `WinmodCommands.ps1` ran on the controller over the new scripts and `backup_edit`: no findings. The AST self-test fixtures I added were not run (no PowerShell 7 here); CI runs them.

## Not done, and why

- Folder Redirection import and the form of the version key, the nested-XML types on a real GPO: no GPO can have the file without the Group Policy Management Console.
- QoS: removed after the failure above. Bulk modeling: optional, not built.
- The first file of a type: Import-GPO drops it; editing `Backup.xml` to list it crashed GPMC (access violation) in every variant tried. If a way is found, the engine can write the file (the tests of item creation show it) and the script must register it.

## For the integrator

- Migration `server/migrations/96701_gpo_edit_plans_redirection.sql` (renumber): adds `redirection` to the plan table's `area` check.
- `server/internal/winmod/grouppolicy/pins.go` changed for every script (`lib.txt`'s path check allows `&`, and `backup_edit` is fixed). Review the pins diff with that in mind.
- `scripts/ci/winmod-ast/WinmodAst.ps1` has one exemption (the AppLocker cmdlets' `-Ldap`), with a good and a bad fixture. `scripts/ci/check-winmod-commands.ps1` also imports DnsClient, NetQos and AppLocker.
- The `create` field of a preference change and `gpp.NewFile` are gone; `userOnly` is gone from the kinds list.
- New files: `server/internal/gpp/nested.go`, `winmod/grouppolicy/{netpolicy,applocker,redirect}.go`, `src/lib_netpol.txt`, `src/lib_applocker.txt`, the script bodies; web `NestedXml.tsx`, `NetworkPolicyPanel.tsx`, `AppLockerPanel.tsx`, `RedirectionPanel.tsx`.
- `docs/operations/group-policy.md` and ADR-0083 (amendments 40 to 44) are updated; ROADMAP, IMPLEMENTATION_STATUS and CHANGELOG are not touched.

## Privacy notes

- None. No real names or addresses in fixtures or docs.
