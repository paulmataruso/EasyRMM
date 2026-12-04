# feat/gpo-rest: the rest of ADR-0083 (final wave, P4)

## Changelog lines

- Group Policy: Scheduled Tasks, Folder Options, Power Options, Internet Settings, Network Options, Start Menu and Regional Options preference items can be added and changed, with an editor for items that keep nested elements (a task's triggers and actions, a TaskV2's task).
- Group Policy: Policy-based QoS policies, Name Resolution Policy Table rules and connection security (IPsec) rules of a GPO can be listed, added, changed and removed from the Network policy tab.
- Group Policy: a GPO's delegation can be changed (add, change, remove a permission) with safeguards: SYSTEM, Domain Admins and Enterprise Admins keep full control, and a change that leaves nobody able to edit or read the GPO is refused.
- Group Policy: AppLocker rules (by path, publisher or hash), the default rules and the enforcement mode of each rule collection can be edited; a change that would block a whole collection is refused.
- Group Policy: Folder Redirection can be edited (which folder goes where, for which group).

## Implementation-status rows

- ADR-0083 amendments 40 to 43: **built, tested on stand-ins, no write run on a domain.** The ten new cmdlets' parameters, the module list and the repository's AST and command-parameter checks were run on the test domain controller (read-only; temporary files in its temp folder, removed).
- Not built: bulk modeling (optional), the Control Panel preference type (the specification names no setting).

## Proven where

- Go unit tests: nested preference trees (the specification's examples), item and file creation for every new type, refusals; Folder Redirection reading the specification's example and editing it (encoding, unknown lines and flag bits kept, new file, refusals); parameter patterns, safeguards and gates of every new action; the new actions are in the lists the gates read; the scripts keep their safeguards. Web: vitest for the nested editor, the Network policy tab, delegation, Folder redirection and AppLocker.
- Test domain controller (172.16.0.73), read-only: cmdlet parameter names of `New-/Set-/Remove-NetQosPolicy`, `Add-/Set-/Remove-DnsClientNrptRule`, `New-/Set-/Remove-NetIPsecRule`, `New-NetIPsecPhase1AuthSet`, `Get-/Set-AppLockerPolicy`, `Set-GPPermission`; `scripts/ci/check-winmod-ast.ps1`'s rules (WinmodAst.ps1) and `WinmodCommands.ps1` over the 16 new scripts and `backup_edit`: no findings, no unresolved command. The AST self-test fixtures I added were not run (the upload to the controller failed after the scripts passed); they run in CI.
- The test domain's GPOs hold no preferences, so no real preference XML could be read: the formats are MS-GPPREF's examples (4.2.x) and MS-GPFR's example (4.3).

## Not done, and why

- **B-proof (a later wave):** every write: QoS, NRPT, IPsec, delegation, AppLocker, the Folder Redirection import (does Backup-GPO include `fdeploy1.ini`, does Import-GPO register the Folder Redirection extension, the `version` key form), the nested preference files being processed by clients. See the open facts in amendments 40 to 43.
- **Bulk modeling:** optional in the package; needs the modeling action to take a list and a results view. Left out.
- The AST self-test fixtures (`ldap_abbrev_other_command.ps1`, `applocker_ldap.ps1`) were not run locally (no PowerShell 7 here).

## For the integrator

- Migration `server/migrations/96701_gpo_edit_plans_redirection.sql` (renumber): adds `redirection` to the plan table's `area` check.
- `server/internal/winmod/grouppolicy/pins.go` changed for every script, because `lib.txt`'s path check now allows `&` (`Documents & Settings`). Review the pins diff with that in mind.
- `scripts/ci/winmod-ast/WinmodAst.ps1` has one exemption (the AppLocker cmdlets' `-Ldap`), with a good and a bad fixture. `scripts/ci/check-winmod-commands.ps1` also imports NetQos, DnsClient and AppLocker.
- New files: `server/internal/gpp/nested.go`, `winmod/grouppolicy/{netpolicy,applocker,redirect}.go`, `src/lib_netpol.txt`, `src/lib_applocker.txt`, 16 script bodies; web `NestedXml.tsx`, `NetworkPolicyPanel.tsx`, `AppLockerPanel.tsx`, `RedirectionPanel.tsx`.
- `docs/operations/group-policy.md` and ADR-0083 (amendments 40 to 43) are updated; ROADMAP, IMPLEMENTATION_STATUS and CHANGELOG are not touched.

## Privacy notes

- None. No real names or addresses in fixtures or docs.
