# feat/hyperv-console-oneclick: a one-click Hyper-V console (WP-A8)

## What changed (for the changelog)
* The Hyper-V console opens with one click and no typed account. The host's agent makes a temporary local account for the one
  session, gives it console access to that one VM (`Grant-VMConnectAccess`), and removes it when the session ends. The dialog's
  account form stays behind **Use another account**, and shows by itself, with one sentence, when the host cannot make an account
  (domain controller, network sign-in denied to local accounts, no grant cmdlet, an older agent, Windows refused).
* A dead-man removes leftover `EasyRMM-C-*` accounts: all of them when the agent starts, expired ones every five minutes.
* The "Account created" log detection ignores the agent's own console accounts.
* The viewer says the host's refusal in its own sentence (it showed "could not be reached" for any refusal before).

## Departures from the brief, with reasons
* The password travels in an `account` control frame on the agent's relay stream, not in the job's typed result: results are
  stored with the job, so it would have been stored.
* The dialog's up-front check (console_info) knows a domain controller and a missing grant cmdlet. The network-sign-in policy is
  checked by the agent when it opens (it reads the effective user rights with secedit, which would make console_info more than a read),
  and the viewer then remembers the refusal in the browser (a key holding a refusal code only) so the next dialog opens on the form.
* "Removed" is not recorded in the audit by the server: the agent removes the account after the server has closed the session,
  so the close row names the account made, and the agent's own log has one line for the removal.
* Account expiry in Windows is set to the session's longest time plus ten minutes, besides the agent's sweep.
* `native.hyperv_console_account.v1` is a new capability; an agent without it makes the dialog fall back (`agent_too_old`).
* Migration `97400_hyperv_relay_temporary_credential.sql` (the integrator renumbers it): `credential_mode` may be `temporary`.

## Proven
* In tests: the account script on stand-ins in Windows PowerShell 5.1 and PowerShell 7 (every fallback, rollback, idempotent
  removal, the dead-man, no password in any output; run locally in PowerShell 7); the agent's manager with a fake account maker
  (frame before ready, removal on every end and failed open, sweep keeps running sessions, no password in the log); the server
  against a real PostgreSQL and a fake guacd (the account frame reaches guacd as the login, the password is in no log, audit
  row, session row or API answer, abuse of the frame ends the session, every end tells the agent); the web dialog and viewer.
* On the CI Windows runner (real): `TestAccountsOnWindows` makes a real account, the real grant on a real VM, a real network
  sign-in with the made password, removal and the sweep.

## Not proven; what the HV1 proof must show
Account made (`Get-LocalUser EasyRMM-C-*`, member of Users only); the grant (`Get-VMConnectAccess`); a console frame through the
real agent and guacd, signed in as that account; after the session, the account and its grant gone; the agent cut mid-session
(service killed) and the account gone after the agent starts, or at its expiry; a domain controller (the VM host or a DC) showing
the form with the reason; the password in no Windows event or PowerShell log (module and script-block logging on).
