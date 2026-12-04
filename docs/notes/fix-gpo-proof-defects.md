# fix/gpo-proof-defects

Fixes for defects a real-computer proof run found in the 1.0.0-rc.15 Group Policy scripts.

## What changed (for the changelog)

- Fixed: the local policy scripts (`local_secedit_read`, `local_status`, `local_pol_read`, `local_policy_apply`, `local_secedit_apply`) failed on
  every computer with "$fn_LASTEXITCODE cannot be retrieved". `gen.sh` renamed every variable of the shared helpers, including PowerShell's own
  automatic and preference variables. Both generators that rename (`grouppolicy/gen.sh`, `activedirectory/gen.sh`) now keep them. No other
  generator renames variables; the Active Directory scripts use none of them, so only the Group Policy scripts changed.
- Fixed: `rsop_read` failed everywhere with "Test-DomainJoined is not recognized". The helper is now its own file (`src/lib_domain.txt`) that
  `gen.sh` adds to `rsop_read` and to the `local_*` scripts.
- New: Resultant Set of Policy for one user. `group_policy.rsop_read` takes an optional `user` (`DOMAIN\name`), runs
  `gpresult /scope user /user <name>` and returns `scope` and `user` with the same summary. The console card "What applies to this computer" has a
  "Show one user instead" box. ADR-0083 amendment 45 (decided in review) records it; amendment 37 had said the user scope was impossible.
- New guards: (a) `server/internal/winmod/autovars_test.go` fails if any embedded winmod script carries `$fn_` before an automatic variable;
  (b) `scripts/ci/winmod-ast/WinmodCommands.ps1` (run by `check-winmod-commands.ps1` on Windows CI) fails on a Verb-Noun command that the script
  does not define, that `Get-Command` does not resolve and that no role-module pattern covers (GroupPolicy, ActiveDirectory, DnsServer,
  DhcpServer, ADCS, Windows Server Backup). The script pins in `grouppolicy/pins.go` changed for the six scripts above.

## Proven where

- Go tests (winmod packages, including the new user validation and guard tests) and vitest for the card: pass.
- The fixed `local_secedit_read` and `rsop_read` (computer scope and user scope) were run on the domain Win11 VM 172.16.0.74 in a
  staging folder under `C:\Windows\Temp`, deleted afterwards. Results: `local_secedit_read` returned ok (domainJoined true, hash); `rsop_read` computer scope returned the domain's GPOs; user scope for `EASYRMM-W11\rmmadmin` returned ok after a third fix found by that run: under strict mode a missing child element of the XML threw, so `rsop_read` now reads optional elements (`ExtensionData/Extension`, `SlowLink`, `GPO` and the others) through `Get-Prop`/`Get-Text`. A domain user was not tried (none has signed in to that VM).

## Not done

- The new command check was not run on a Windows CI runner from here (no PowerShell 7 on this machine); it was not run anywhere yet, so its first CI run may list commands needing the allow-list.
- The role-module allow-list is by noun pattern, so a typo inside a role module's own nouns is caught only on a runner that has the module.
