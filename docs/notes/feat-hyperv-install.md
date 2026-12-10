# feat/hyperv-install: the VM agent install as one action (HV-4)

Branch `feat/hyperv-install`, from `origin/main` (rc.35), merged with `origin/feat/hyperv-simple` (builder A) for the saved-account
`Resolve`. Spec: `research/hv.md` HV-4 and "Decided after review". No new ADR (ADR-0104 is amended in its operations text:
`docs/operations/hyperv-access.md`). No migration: the install table's `detail` keys (`step`, `address`) already carry what a
failure shows, so prefix 99850 is unused.

## Why "cannot connect" (the cause, not a patch)
* Windows already used PowerShell Direct; Linux needs SSH from the host's agent. Neither is the failure.
* A guest with no route to the server cannot be managed whatever the install does (the agent calls the server for its whole life).
  The defect was that the message did not say so, the check was a separate dialog step, and **no failed check was recorded**.
* The rc.33 Linux `bad_params` is fixed on main.

## What is built
* **One action.** `install/autoInstall.ts` runs when the dialog opens: probe (system), Linux SSH key read, then a check of each
  server address from inside the machine until one is green, then the install from that check. Typed password, key and sudo
  password live in the dialog's state only until the install starts. `InstallDialog.tsx` shows the steps, the single question
  when something is missing (`Question`), or the failure (`FailedRun`).
* **Saved account.** `agentinstall.Resolver` / `SavedAccounts` (`accounts.go`): `rdpcreds.Resolve(host, guest)` then
  `OpenForHyperv` with the person's web session (step-up and remote-desktop right checked, use audited by the store). Only
  group, site and organization accounts are used: a credential saved on the host itself is the host's sign-in. A refusal or
  nothing saved is `account_needed` (409, before any job), and the dialog asks once. `Check` now also asks for step-up.
* **Site and typed confirmation.** The computer joins the host's site (`enrollment.manage` checked there); the typed
  `install:NAME` is gone, step-up stays. `Options` no longer lists sites.
* **Audit.** `OnResult` for the Windows and Linux preflight writes `hyperv.agent_install_check_failed` in the result's own
  transaction: step, code, address, VM, host, os; a green check writes nothing. Untrusted values are cut and matched against
  their forms.
* **Plain failure.** `guest_no_route` / `guest_no_dns` texts name the VM's network and the fix; the dialog adds the step, the
  server addresses tried, and the address the machine tried.

## Departures
* The orchestration is in the browser (the server holds no password between the check and the install, as before); the
  server's two guards (a green, fresh check of this VM; one open install) are unchanged.
* The Linux SSH key is still confirmed by a person once. Trust-on-first-use by the host was not adopted: it would send a
  credential to whatever answers at the address.
* The Linux SSH port is 22; a machine on another port is not offered (the API still takes `sshPort`).
* `account_needed` is the install's own code; builder A's `credential_needed` (console) has other words. Both are kept.

## What a real-machine proof must show
1. Isolated VM (private switch, no NAT): the dialog stops at "Reaching the EasyRMM server" with the addresses tried and the fix;
   audit has `hyperv.agent_install_check_failed` with `guest_no_route`; nothing in the guest, no token row.
2. Routed Windows VM with a saved site-level guest account: one click, no prompt, enrolled into the host's site, linked.
3. Same with no saved account: one prompt, then install; the password is in no log, audit row or install row.
4. Linux VM: fingerprint confirmation once, install over SSH, enrolled.
5. Wrong password: stops at "Signing in to the machine", one audit row, other addresses not tried.
