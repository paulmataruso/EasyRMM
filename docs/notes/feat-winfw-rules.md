# feat/winfw-rules (FW1): Windows firewall rules

## What changed (for the changelog)
- A rule can be named by its exact `Name`: `ruleId` on `rule_get`, `rule_update`, `rule_delete`, `rule_enable`. Writes look in
  the persistent (local) store only, so a Group Policy copy that shares the Name is never touched, and rules that share a
  display name can each be changed. A call with only `displayName` behaves as before (`ambiguous` when two match).
  `displayName` stays on every write: it is the typed confirmation's subject (this keeps `rule_update`'s shape for Hyper-V W3).
- `rules`, `status` read the active store: each rule has `store` (Local, GroupPolicy, ...), `gpo`, `owner`
  (easyrmm, policy, other), `editable` and `why`. `rules` pages with `offset` (next page: offset + returned).
  `status` counts `local` and `policy` rules; a profile says `localRulesIgnored`.
- New fields on create and update: `localAddress`, `service`, `interfaceType`, `interfaceAlias`, `icmpType`,
  `edgeTraversalPolicy`. `PortsPattern` takes `RPC`, `RPCEPMap`, `IPHTTPSIn`, `IPHTTPSOut`, `Teredo`, `PlayToDiscovery`
  (checked for field, protocol and direction). Protocol numbers are 0 to 255.
- New reads: `choices` (services, adapters), `programs` (Uninstall keys, paged), `program_files` (.exe under a folder,
  depth 3, 200), `browse` (folders and .exe of a local fixed disk; refuses shares, device paths, `..`). New write: `rule_enable`.
- Writes refuse: Group Policy and Windows rules (`managed_by_policy`), Core Networking (`core_networking`), outbound rules
  EasyRMM did not add (`foreign_outbound`, until FW1b), and turning off or deleting an inbound TCP allow rule while someone
  is connected through its ports (`session_open`; `allowSessionCut: true` overrides). `would_cut_agent` and
  `agent_guard_rule` are kept (update, enable, delete); a Block of `IPHTTPSOut` counts as a block of port 443.
- `Get-AgentPeers` and `ConvertTo-RuleDto` are one variant each (the two copies had the same code or differed only in
  description, now a flag). Scripts regenerate with `gen.sh`.
- Types for the console are in `web/src/api/types.ts`.

## Decided in review
- `ruleId` is a plain text parameter (the rule's `Name`), not an object `{store, name}`: the module has no object type, and
  writes always mean the local store. `rule_get` takes an optional `store` to read a Group Policy copy.
- Fields at their default are left out of a rule's JSON to keep pages small (missing = Any / no service / Block).
- `rules.ps1` timeout raised to 180 s (six filter reads on the active store).

## Proven
- Local: `go test ./server/internal/winmod/... ./server/internal/fwcatalog/`, gen check, AST/`$env:` lint tests. No PowerShell locally.
- Windows runner (windows-latest, Windows PowerShell 5.1), `TestRulesOnWindows` and `TestReadsOnWindows`: green (run 47593590537). They create a rule with every new field and read it back, change two same-name rules each by Name, change a built-in rule by Name, clear a field, refuse Core Networking and foreign outbound rules, page the whole list, and read programs, executables, the folder browser (UNC, device and .. refused) and choices. No Group Policy copy on the runner, so the duplicate-Name GPO case is only for F-W2.

## Not done / open
- No `testdata/real/` fixtures: no real machine was used (proof runner: F-W1, F-W2).
- GPO duplicate-Name listing (per-rule filter reads) and `localRulesIgnored` are unproven without a domain.
- `session_open` and `foreign_outbound` are conservative; FW1b adds the 3-minute revert that lets foreign outbound edits through.
- The drift check still reads `{"enabled":true}`; the active store has more rules, so it may report `Incomplete` more often.
- ADR-0089's action table needs the new actions (WP0 owns ADRs).
