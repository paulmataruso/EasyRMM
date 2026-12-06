# feat/winfw-policy (FW3W): the Windows firewall policy wizard

Base: `feat/winmod-linux-native` ba9e77b7, with FW1 (`feat/winfw-rules`), FW3S (`feat/fw-policy-api`) and HR (`feat/hostrun`, merged twice: the second
time with the `TickCount` wrap fix) merged. Plan: section 3.6 and package 15.

## Built
* `server/internal/winmod/firewall/policy/`: `policy.go` (the `fwpolicy.Backend`, the change modules `firewall_policy` and `firewall_policy_undo`, the
  rules built from the spec, the result recorder), `src/` and the generated `scripts/`, `runner/firewall-revert.txt`, `pins.go`.
* `../gen.sh` also builds the policy: head, then hostrun's `lib.txt` and `change.txt` and the wizard's functions through `prefix.py`, then the
  firewall fragments it reuses, then the body. Scripts that arm the way back (`# @runner`) carry the runner and its SHA-256.
* Scripts (native jobs of the new kind `windows_firewall`, parameters as JSON on stdin like every module script): `policy_preview`,
  `policy_apply`, `policy_undo`, `policy_status`, `change_keep`, `change_revert`; and the catalogue read `windows_firewall.policy_ports` (the computer's
  Remote Desktop, WinRM and SSH ports; its snapshot is how `Backend.Ports` knows the real RDP port: never 3389 by default).
* Migration `99991_windows_firewall_policy.sql`: the job kind `windows_firewall` in the two `jobs` constraints.
* `app.go` (one block and one catalogue argument), `jobs/native.go` (the kind), `jobs/jobs.go` (the kind in two filter lists), `firewall.go`
  (`ServerEndpoints()`), `scripts/ci/test-firewall-policy.ps1` and its step in `backend-tests.yml`.

## What it does
* Rules: `EasyRMM-P-<opId8>-NN`, group "EasyRMM policy", `-Profile Any`. 01 allows everything from the management networks; then the chosen
  services on the host's real ports (one rule per service and protocol), extra ports, ping, and (found on the computer) a DHCP/DNS rule for
  virtual switches. Scopes: any, `LocalSubnet`, management, typed.
* Apply: judge (same code as the preview) -> refuse before anything -> arm hostrun's keep-or-revert (task proven to run as SYSTEM) -> rules ->
  turned-off rules -> profiles (Enabled, DefaultInboundAction Block; local AllowInboundRules False is set True) -> self-check (rules present and for
  every profile, profiles block, outbound unchanged, every open RDP/WinRM/SSH session still allowed). Any failure: revert now and wait, then
  `probe_failed`. Nothing else is persisted; the firewall stores each change at once and the runner is what puts it back.
* Preview (changes nothing): `before`, `after`, `changes`, `listening`, `willBlock`, `sessions`, `bridges`, `existingAllows {id,text,offered,why}`,
  `unparsed` (always empty on Windows), `reloadDrops`, `warnings`, `refusals`, plus `serverAddresses` added by the server.
* Refusals: `no_firewall_tool`, `revert_unavailable`, `revert_pending`, `inbound_rules_blocked_by_policy` (policy `DoNotAllowExceptions`),
  `local_rules_ignored` (`AllowLocalPolicyMerge` 0), `managed_by_policy` (policy sets the inbound default), `ports_changed`, `not_offered`,
  `would_cut_session`, `no_way_in`.
* Never offered to turn off: Group Policy and Windows rules, Core Networking, EasyRMM's own rules (agent guard stays), rules of the EasyRMM agents,
  rules of a role the computer runs (AD DS/ADWS, DNS, DHCP, CA, Hyper-V, shares), rules a session open now uses.
* Undo is a change of its own behind the same revert: only what is still as the policy left it goes back, the rest is named (`skipped`);
  reverting an undo puts the policy back.
* Keep answers the host's own word (`kept`, `already_reverted`, `reverting`, ...); the revert-now script waits for the task and reports.
* The firewall's `rule_*` and `profile_set` actions are registered as writes the open change gates (`revert_pending`).

## Decided in review
* Jobs are native (not catalogue actions) because package changes builds the keep and revert jobs as native jobs; the apply and undo are started
  only by `fwpolicy` (preview, typed name, step-up first).
* The server builds every rule (names, ports, addresses); the scripts only judge and make them. This keeps text building out of the scripts (AST check).
* `gen.sh` rewrites hostrun's `& $Persist $e` to `$Persist.Invoke($e)` in the scripts only (the AST check bans the call operator on a value; the
  wizard never passes a block); it fails if hostrun's line changes.
* "Persist at keep" has nothing to do on Windows (the firewall persists at once); keep only removes the task and file.
* Ping "block" does not turn off Windows' own ping allow rules by itself; a warning says so and the rules are offered with the per-rule disable.

## Proven
* Go: unit tests (pins, gen check, runner embedded, apply order, rule building, parse, change jobs); AST check on every generated script in
  `pwsh` (Linux container): clean. `go build`, vet, `go test` of winmod, jobs, changes, fwpolicy, app.
* Windows CI (`backend-tests.yml`, step "Firewall policy wizard"): see the end of this file.
* Not proven on a real machine: SK-4 to SK-6 and F-W3 to F-W8 on the Win11 VM (the coordinator holds .74 for FW1b; I staged nothing there and
  changed nothing). Domain and Hyper-V role rules; Group Policy applied by a real domain (the CI sets registry values only); restart and
  power-off inside the window (hostrun's cases cover the triggers).

## Not done
* Keep and revert-now are not on the agent's quick lane (`NativeJob` has no lane; a one-field addition in `jobs/native.go`).
* No Go integration test against PostgreSQL for `record` (needs a database; `fwpolicy` has the apply and undo rules covered).
* The console owner of a policy rule is "other" in the rules list (FW1's `Get-RuleAccess`); not changed here.
* Migration 99991 rewrites the two `jobs` constraints with the list at the base; the integrator merges it with the SSH kind's.

## Windows CI results

* Run 47616585856 (backend-tests.yml on feat/winfw-policy, head before the lint-only commit): the step "Firewall policy wizard (Windows PowerShell 5.1, real firewall)" passed all its cases, and hostrun's step passed. The golangci-lint failure of that run (misspell, one De Morgan) is fixed in the next commit.
