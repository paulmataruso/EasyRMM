# feat/hyperv-agent-install: WP-A6, the one-click "Install EasyRMM agent" into a Hyper-V VM (Windows path, shared orchestration)

Base: origin/main (rc.27) with origin/feat/hyperv-guests (WP-G, aa771cec) merged (it was a fast-forward). Migration `97200_hyperv_agent_installs.sql`
(the integrator renumbers it). Branch pushed, no PR.

## What was built

- **Token, operation, watcher, enrollment hook, link** (`server/internal/hyperv/agentinstall/`):
  - `Options`, `Probe`, `Check`, `Install`, `Get`, `Cancel`, `Cleanup`.
  - A check (the preflight, with the guest account typed) must be green, of this VM, on this host, finished less than five minutes ago, before
    the token is minted. The token is one use, one hour, **never kept** (`token_sealed` is NULL: `agents.CreateInstallToken`, new in
    `agents/install_token.go`), tied to a site of the host's organization where the caller holds `enrollment.manage`, and revoked whenever
    the install ends in any way (`end` is the one place an install ends).
  - The enrollment hook is one call in `agents.enrollSite` (`OnTokenEnrolled`), in the enrollment's own transaction. It records the
    computer, sets `enrolled`, links the VM in `hyperv_guests` with evidence `install_token_unconfirmed`, revokes the token, audits.
    A token whose organization is not the host's links nothing (`enrolled_unverified`).
  - The watcher (`Tick`, every 15 s): reaper (pending over 2 minutes: token revoked, `setup_timeout`), a start with no answer for 5 minutes,
    10 minutes with no guest progress (35 with progress) is `enrollment_failed`, the progress read (`vm_agent_install_status`, one per poll,
    no guest credential), confirmation of the link (serial number or a MAC matches: `install_token_confirmed`), a contradiction becomes
    `enrolled_unverified` and the link a **proposal** in `hyperv_guests`, nothing revoked; `done` when the computer's agent is online. Purge
    after 90 days.
  - One open install per `(organization_id, vm_id)`: the partial unique index; `already_running` answers it.
- **Routes** (`hypervapi/install_routes.go`, its own `Register`): options, probe, check, install (step-up, typed `install:<vmName>`), get,
  cancel, cleanup (step-up, typed `cleanup:<vmName>`). Every answer is `no-store`. A password is decoded straight into `hvaccess.Secret` and zeroed.
- **Blockers hunk:** `blockers.BlockersOf` lists an open install of the host; `relay/store.go` `vmBusy` counts an open install (the follow-up
  from the wave); `winmod.Action.EndsVM` + `jobs.Service.SetVMGuard` refuse `vm_shutdown`, `vm_restart`, `vm_save`, `vm_turn_off`, `vm_reset`
  and `vm_delete` while an install is open in the VM (`agent_install_running`, before any job exists).
- **`agent_install` journal kind:** an inline journaled operation (like `vm_delete`), written before the guest session opens; `kind` is
  free text in the schema, so the "schema entry" is the action's `Operation: "agent_install"` and the journal's own entry.
- **The in-guest steps** (`winmod/hyperv/install/`): `Invoke-GuestInstallBlock` runs the six steps (a folder with an ACL, the cleanup task
  first, `run.ps1` and `c.json`, the install task, `t.dat` last, start). A test hook `$Cut` stops it as if its process died after any step.
  `run.ps1` reads and **deletes the token file first**, puts the token only in its process environment, runs the documented `install.ps1`
  download with the key pin, removes the folder and the install task. The cleanup task stays two hours to remove the progress value.
- **The web dialog** (`web/.../hyperv/install/`): starts with "Needs a network path from the VM to the EasyRMM server."; probe on open
  (hostile guest text shown as text); site, server address, account; Check; Install (typed confirm, step-up by the client); five steps;
  Cancel; Clean up; the linked computer as a link, "needs a check" for an unconfirmed or unverified link. The VM line "Install EasyRMM agent"
  (`hyperv.manage`, tier 3) is one spread in the single `VM_ACTIONS` registry.
- **AST rules** for `winmod/hyperv/install` (`scripts/ci/winmod-ast`): `guest-session` (Invoke-Command only with `-VMId`, no `New-PSSession`, no
  `-ComputerName`/`-Session`/`-AsJob`), `token-param` (no `-Token <variable>`), `secret-text` (no `ConvertFrom-SecureString`); fixtures for each.

## Departures from the plan (decided in review)

1. **Inline journal, not a runner sequence.** A runner step cannot hold the guest credential (the journal never holds a secret), so the start
   script runs the guest steps itself, journaled first, with `inline` and its own PID, exactly as `vm_delete` does. The six in-guest steps are
   the guest's own and report through its key-value item; the journal has two steps (`checks`, `guest`). A host agent that dies mid-install
   leaves an interrupted record (`runner_stopped`) and the guest self-cleans by its timer. Resume and Roll back are not meaningful for this
   kind; Close and Clean up are. No steps file for the kind.
2. **No host hold** (`NoHold`): the install changes the guest only.
3. **Timeouts** 120 s (preflight), 150 s (start, clean-up), against the plan's 60 and 30: the spike measured 26 to 41 s for a first sign-in.
4. **Session errors** cannot be told by text (a repo rule forbids deciding by a message, and the spike says the text cannot tell "not ready"
   from "not supported"). The pre-checks decide those (running, heartbeat OK, KVP says Windows, not shielded). A wrong password is told by the
   error's number and by failing within 15 s (the spike: the other failures take about 30 s). **This is a heuristic and unproven;** I4 on HV1
   confirms it. `guest_service_missing` is not detectable (a stopped or disabled `vmicvmsession` does not block a session, S-A6) and is never given.
5. **The token reaches the guest as bytes** in the session's argument list (never a string, a literal or a parameter of a cmdlet); the password
   only as a `PSCredential` built with `SecureString.AppendChar`. Whether module and script block logging stay clean is I2b on HV1.
6. **Contract:** two refusal codes added to `contract.json` and regenerated: `install_failed` and `agent_install_running`. `already_installed` is
   the reused code, whose sentence in the console's table is about the Hyper-V tools; the install dialog says its own words for it
   (`InstallDialog.tsx`), and the table is untouched.
7. **Linux** is not here (WP-A7). The dialog says so when the probe says Linux; `os: linux` is refused by the scripts (`not_supported`).
8. **Menu text:** the line is "Install EasyRMM agent" as asked; the sentence about the network path is the first thing in the dialog (the
   registry has no hint field, and adding one is a shared hunk).
9. **Shared hunks:** `agents/service.go`, `agents/enroll.go` (the hook), `jobs/service.go`, `jobs/winmod.go` (`VMGuard`),
   `winmod/winmod.go` (`EndsVM`), `lifecycle/lifecycle.go` (the `EndsVM` set), `winmod/hyperv/hyperv.go` (one line),
   `hyperv_safety_test.go` (the two guest functions may delete: they run in the VM), `blockers/blockers.go`, `relay/store.go`, `app/app.go`
   (service, hook, guard, routes, run), `vmRegistry.ts` (one spread), `vmaccess.test.tsx` (the registry's last four keys).
10. **Checkpoint apply and VM move** are wave 3 and not in this base: when they land they must set `EndsVM: true` (named in `lifecycle.go`).
11. **Clustered or shielded VMs:** `Assert-VmChangeable` refuses them in the script.
12. The `agent_install` operation record also keeps `ChangeBlocker` honest: while it is open (a minute or so) a firewall change on the host is refused.

## Proven where

- **Go unit:** the catalogue (permissions, tiers, secrets sealed and absent from the audit copy), the parameter checks (https address only, GUID,
  pin), the pins, the typed results hold the contract, an unknown result field is refused, the generated scripts match `src/` (`gen.sh --check` test).
- **Go integration, PostgreSQL 18.7 in a container named `a6-hvinstall-pg`, removed after:** the cases in `agentinstall` (a green check
  needed and fresh and of this VM; every refusal; token one use, one hour, unkept; no secret in the row, the audit log or the token's row;
  one open install per VM across hosts; failed start revokes the token; host answers move the state; hostile progress kept out; guest
  stopped; refused start with and without a clean-up; real enrollment through `agents.Enroll` links and confirms and finishes; a
  contradicting report is a proposal; a token of another organization links nothing; an ordinary token is ignored; the reaper and every
  timeout; cancel; clean-up; options and visibility, 404 for another organization; guard and blockers; allowed detail keys; purge); the
  routes (`hypervapi`, step-up first, no secret in any answer); the VM guard in `jobs`; `vmBusy` for each open and ended state.
- **Web:** vitest (19 cases: the permission matrix, the registry, the first sentence, hostile guest text as text, Install off until a green
  check, the red check naming step and address, the typed confirmation, the progress, an open install followed, the clean-up), `tsc`, the
  impeccable detector.
- **Windows PowerShell (GitHub Windows CI on this branch, `backend-tests.yml`):** `scripts/ci/hyperv-standins/cases/install.ps1`, run by the
  existing Hyper-V helper steps (Windows PowerShell 5.1 and 7, stand-ins and the runner's real Hyper-V): each cut a to f (no token file
  before step e, a timer from step b, the token in no file but `t.dat`, no task and no progress value), the ACL, a second run, a failure after
  the token took it away, `run.ps1` (token file deleted before the installer, token only in its environment, failed installer leaves
  nothing), the clean-up by install ID only, every preflight step that can be red without a TLS server, the host's call with a fake session
  (by VM ID, the block as the function's text, the password only a credential, the token only bytes), no secret in the journal entry, hostile
  text, and on a real VM with no OS the probe, the status and the refusals before anything is written. The AST self-test runs in
  `check-winmod-ast.ps1`.
- **What the Windows runs found and fixed** (three dispatches of `backend-tests.yml` on this branch): `c.json` held the registry path with
  unescaped backslashes (it would have failed on every real guest; now written by `ConvertTo-Json`); `Set-ItemProperty -Type` is not a 5.1
  parameter (now `New-ItemProperty -PropertyType String -Force`); PSScriptAnalyzer refused the credential helper's names (`$Password`,
  `$Cred`) and two unused parameters; a one-item task list needs `@()` under strict mode in the cases. The Hyper-V helper steps (stand-ins
  and the real Hyper-V, Windows PowerShell 5.1 and 7) and the harness self-test passed on the second dispatch.
- **CI on this branch (GitHub, dispatched by hand):** `backend-tests.yml` run 47809124594 is green on a68d2542, the commit that fixed `New-ItemProperty`
  (every job, including the four Hyper-V helper steps and the harness self-test, PSScriptAnalyzer and the command-parameter check); the later commits
  changed Go only (a test, the blockers query, the app's adapters), which `golangci-lint` and the unit tests checked locally. `integration-tests.yml`
  run 47852589985 is green, floors included. Two earlier integration runs failed on things that are not this branch's: a Pebble port collision
  (`TestOnlyTheNamedAccountIsStored`) and a race in WP-A2's `TestSavedCredentials` (the relay's own `relay_close` job is counted as the one the
  refused credential must not start); it passed three times in a row locally. The move test's missing decisions for the two Hyper-V tables
  (`TestMoveDispositionOfEveryTable`) were this branch's and are fixed here, `hyperv_guests` (WP-G's table) included.
- **Not run on any real host:** none was allowed. P-A proves, after release: I1 to I11, F-A9 to F-A11 on HV1 (real cuts, the wrong password
  heuristic, logging I2b, a domain-joined and a Windows 10/11 guest, the green preflight path with a real TLS server, the progress through
  Data Exchange, the link confirmation with a real serial number).

## Not done, and why

- Linux (WP-A7), the Tasks section's install rows and the VM summary row: the install is followed in its own dialog; the operation shows in Tasks
  as a record of kind `agent_install`. A summary row is a small follow-up.
- Ending an open install when the guest link changes, and the F-A17 live migration case (wave 3).
- `docs/operations/hyperv-access.md` is WP-A0's file; nothing was added there.
