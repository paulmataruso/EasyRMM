# feat/compliance-guards (P1b, guard rules and BitLocker): notes for the changelog

Based on `origin/feat/compliance-rest` (af3f7fa6, which already holds the P1B ADR amendments; mine are "Built" notes that say where the build differs).
Migration: `97401_compliance_guards_signin.sql` (the integrator renumbers). Part 2 (renaming, domain controller fixes) is below.

## What was built

- **Guard rules in the hardening script** (`windows.ps1`, module `accounts`): six new settings, tier 3: `accounts-admin-disabled` and
  `accounts-deny-network|interactive|rdp|service|batch`. Deny rights are written through a new `rights` store (secedit `USER_RIGHTS`),
  which adds accounts and never removes one; undo restores the earlier holders. The script refuses (reason "Left: ..."):
  a deny right naming Administrators, SYSTEM, the agent's account, the only enabled administrator, Domain/Enterprise Admins (on a
  domain controller), Remote Management Users on the network right, or "local account" classes when that would name every
  administrator or the agent's account; and the built-in Administrator disable with no other enabled administrator. Anything unread refuses.
- **Options** `deny-logon-risk` and `last-admin-risk` (script, `WindowsHardeningOptions`, the Hardening page's Accounts module).
- **Fix queue:** guards `deny_logon` and `last_admin`, offered only on their own settings, typed lift item by item, recorded on
  the item, the agreement and the audit row (migration 97401). `checkLifts` now ties items per guard, not per module.
- **Six new controls** (generated library, both Windows baseline profiles), manifest updated with `packlint -update`.
- **BitLocker hand-off:** `win.bitlocker.protected` has a tier 3 fix (own warning `warn.t3.bitlocker.v1`, no undo) that runs the
  BitLocker module's `bitlocker.enable`. Refuses with no TPM before anything is recorded; the module's escrow gate runs before a
  job exists; the agent checks the TPM, escrows, waits for verification, then encrypts (existing agent flow).
- Console: the fix dialog needed no change (it renders the server's guards); a vitest covers the new guard. Docs: ADR-0073 and
  ADR-0078 "Built" notes, `docs/operations/compliance.md`.
- Fixed in passing: three counts in `engine_integration_test.go` that the previous builder's two Active Directory controls had
  already made stale (289 to 297 controls, 174 to 182 Windows controls, 24 to 26 in the domain controller profile).

## Proven where

- **Tests:** PowerShell 7 (docker `mcr.microsoft.com/powershell`) runs the guard functions on a matrix of contexts
  (`hardening_guards_pwsh_test.go`), the apply/undo flow harness (guard refused, allowed, lifted, undone), and the rights file
  format. Go unit tests for the guard table and `checkLifts`; integration tests (PostgreSQL) for the lifts and the BitLocker
  hand-off (no TPM x4, escrow gate refuses with no job, the gate asked before the job, job kind and action, agreement with the
  typed name and step-up). Vitest for the console lift.
- **Real computer (domain Win11 `easyrmm-test-win11`, read-mostly):** the real context reader (agent account, enabled
  administrators) and every guard on it gave the expected refusals; `Win32_Tpm` has no row, so the no-TPM refusal applies
  there; and the rights store was proven with a write, read-back and restore of `SeDenyInteractiveLogonRight` (adds Guests
  to the Guest entry, restored to the original; WinRM stayed up). That run found a real bug (an array literal made the
  right and its holders two lines), now fixed and covered by a test.
- **Not run on a real computer:** a full `apply` of the script through the agent (the VM has no EasyRMM agent), the lifted
  deny-network write (it would cut WinRM on the VM), the domain controller reading of Domain Admins and the domain SID,
  and BitLocker enable (never on a VM, by rule).

## Not done, and why

- Renaming an account (no guard; no setting in the script yet).
- Domain controller fixes (another builder).
- Group members of Administrators are not expanded (a group is not counted as an enabled administrator, so the guards refuse more, never less).
- The BitLocker volume is fixed to `C:`; the TPM check reads the last inventory, and the agent checks again.
- Playwright was not run (no new spec).

## Part 2: renaming and domain controller fixes (merged feat/gpo-rest first)

- **Renaming:** settings `accounts-rename-admin`/`-guest` (tier 2), script options `rename-admin=NAME`/`rename-guest=NAME`, Go options
  `RenameAdmin`/`RenameGuest`, fix request `names` per item, migration `97402_compliance_fix_new_name.sql` (the name is kept so an
  approval renames to the agreed name), console field in the fix dialog. The name is in the job options (audit row) and the result value.
- **Domain controller fixes:** new Group Policy module action `group_policy.dc_compliance_apply` (script `dc_compliance_apply`, pinned;
  `pins.go` has one new line). It writes one of four registry settings with `Set-GPRegistryValue` into "EasyRMM Compliance - Domain
  Controllers" (created if missing, linked to the Domain Controllers OU), refusing the Default policies. Four `win.dc.*` controls now
  have a tier 3 fix (warning `warn.t3.dc.v1`); the queue refuses a computer that is not the chosen controller (`SetControllers`, wired in
  `app.go`). Preview: the control's preconditions state key, value and GPO.
- **Security-template settings (decided in review): not written.** On a controller the items are not offered; the console shows
  "Fix in Group Policy Management" and the exact GPMC path (`fix/template.go`).
- Fixed: `96701_gpo_edit_plans_redirection.sql` from feat/gpo-rest had no goose markers, so no test database could migrate; added them.
- Counts in `engine_integration_test.go` updated (299 controls, 184 Windows controls).

### Proven where (part 2)
- Tests: PowerShell 7 flow harness for renaming (no name skips, name applies, undo restores); Go unit tests (names, options, template paths);
  PostgreSQL integration for the domain controller path (not chosen refused with nothing recorded, chosen creates the module job with the
  setting and audit row, template settings blocked with the path).
- **Test domain (DC 172.16.0.73):** the generated `dc_compliance_apply.ps1` ran on the controller with three constants changed (GPO name
  `EasyRMM-P1-DC-Compliance`, link target OU `EasyRMM-Test`, staging folder `C:\Windows\Temp\EasyRMM-P1-7f3a91`): it created the GPO,
  wrote `SupportedEncryptionTypes` (Kerberos policy key) and `LDAPServerIntegrity`, read both back with `Get-GPRegistryValue`, and linked
  to `EasyRMM-Test` only (Domain Controllers OU links unchanged). Then the link, the GPO and the folder were removed; the DC holds only
  the two Default policies and the pre-existing `EasyRMM-Test-GPO`. Nothing under ProgramData or Program Files was touched.
- Not proven: the real name and the Domain Controllers OU link, a Group Policy refresh applying the values on a controller, the module
  action through the agent, and the rename on a real computer (the VM has no agent; renaming is not worth risking WinRM).
