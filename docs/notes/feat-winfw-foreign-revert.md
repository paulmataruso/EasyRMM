# feat/winfw-foreign-revert (FW1b): Windows foreign-rule revert

Base: `origin/feat/winmod-linux-native` (ba9e77b7) with `origin/feat/winfw-rules` (FW1) and `origin/feat/hostrun` (HR, merged again at
2fb4c124). Plan: section 2.4 and package 16. Migration prefix 99992.

## What was built
* Three new catalog actions, `windows_firewall.foreign_update`, `foreign_delete`, `foreign_enable`. Each is a change (module
  `windows_firewall_rule`, round trip, 3 minutes by default, `opId` required, `windowSeconds` optional 60-1800). The script finds the
  rule, runs every guard of the plain action (policy, Core Networking, agent guard, `would_cut_agent`, `session_open`), saves the rule
  (all filters), arms hostrun's `Install-ChangeRevert` (SYSTEM task, dry run, folder and runner pinned), and only then changes the rule.
  A failure after arming starts the revert at once (`change_failed`).
* Plain `rule_update`, `rule_delete`, `rule_enable` now refuse a rule EasyRMM did not add (`foreign_change`); the foreign actions refuse
  one it did (`not_foreign`). A rule read says `viaChange: true`; outbound foreign rules are no longer read-only (`foreign_outbound` gone).
* New refusals: `Assert-NoOutboundAllowLoss` (removing, disabling or narrowing an outbound allow while a profile blocks outbound by
  default), `rule_not_restorable` (IPsec, Store app, owner, source mapping, platform: the restore could not reproduce the rule).
* The runner `runner/firewall-revert.txt` (hostrun libs + `Restore-ChangeState` / `Test-ChangeProbe`): puts each saved rule back by
  Name (Set, or New when deleted), reads it back and compares every field. Pinned by SHA-256 as a constant in each arming script.
  `gen.sh` gained `@hostrun`, `@runner`, `src/foreign.txt`, `src/<name>.head`, and checks `runner/`.
* `change_control` (script, native job kind `windows_change`, migration 99992): keep, revert now and status of a change. Its verb and
  opId reach it as standard input through a `[Console]::SetIn` line the server puts in front, so it passes the AST rule. It is generic:
  FW3W can use the same jobs for its module (`ChangeModuleFor(name)`).
* Server: `foreign.go` (`RegisterChanges` called from `app.go`, `RecordForeign` hook settles armed / refused / reverting from the
  action's result, `RecordControl` settles from keep/revert/status results). The change is kept by the server's round trip, never
  by a person. All firewall writes are registered with the gate.
* Console: `DeviceFirewall.tsx` sends rules with `viaChange` to the foreign actions (with `ruleId` and a new `opId`) and shows
  `RevertBanner`; `types.ts` `viaChange`; banner label for the module.

## Proven
* Go: unit tests (actions, pins, runner constants match the runner file, control job input, result parsing); PostgreSQL integration
  tests (settling, gate refuses every write while a change is open); coverage 91.8 with them. `gen.sh --check` clean after the HR merge.
* Real Win11 .74 (PowerShell 5.1, harmless rules I made, marked foreign by having no EasyRMM group): enable not kept -> reverted
  by the task with nobody running; update of 6 fields, and delete, on an outbound Block (program, subnet, interface type), ICMPv4
  type 8 with edge traversal, UDP range with a service, and a group-less rule: each put back by Revert now and read back identical,
  rule recreated identical after a delete; keep leaves the change and removes task and runner file; second change `revert_pending`;
  `not_foreign`, `core_networking`, plain `foreign_change`. State restored (no key, folder, task or rule left; 525 rules as before).
* Windows CI (windows-latest, Windows PowerShell 5.1, run 47620980651, temporary push workflow, since removed): `TestForeignOnWindows`, `TestRulesOnWindows`, `TestReadsOnWindows` pass. The AST check reports no finding in the foreign or change_control scripts; it still reports four FW1 findings (`string-build` at `programs.ps1:62,67`, `rules.ps1:176,195`), not touched here. `gen.sh` leaves hostrun's `& $Persist` line out of the firewall scripts (a dynamic command the AST check bans; keep never passes one).

## Decided in review
* Separate foreign actions instead of an optional opId on the plain ones (a change action must require its opId).
* All foreign rules, inbound too, go through the change (the task says edit, disable or delete); Core Networking stays refused.
* A result of `command_failed` leaves the change `armed` so the server reads the host's own record at the deadline.
* Module name `windows_firewall_rule`, job kind `windows_change`.

## Shared files touched (integrator: please check)
`app.go` (one hunk), `firewall.go` (one `Rule` field, one return line), `RevertBanner.tsx` (one label), `types.ts`, `DeviceFirewall.tsx`
(FW4a rewrites it: carry the `viaChange` routing), `lib.txt` (Get-RuleAccess, Assert-Writable, DTO). FW3W will add its own
`change_keep`/`change_revert`; use `change_control` and `ChangeModuleFor` instead. Migration 99992 is 99920's job-kind list plus
`windows_change`.

## Not done
* The real Task Scheduler paths across a restart or power-off are HR's. Agent killed mid-change: the task does not depend on the agent
  (proved by running it with no agent involved); the keep-by-round-trip with a real server and agent is not proven (F-W9 on the proof run).
* The web test could not be run here (the shared node_modules lacks remark-gfm); typecheck of the touched files is clean. No new web test.
* The Windows runner's AST check was not run locally (no pwsh).
