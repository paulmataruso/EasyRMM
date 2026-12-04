# feat/compliance-guards (P1b, guard rules and BitLocker): notes for the changelog

Based on `origin/feat/compliance-rest` (af3f7fa6, which already holds the P1B ADR amendments; mine are "Built" notes that say where the build differs).
Migration: `97401_compliance_guards_signin.sql` (the integrator renumbers). Not built here: the domain controller fixes (a later builder).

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
