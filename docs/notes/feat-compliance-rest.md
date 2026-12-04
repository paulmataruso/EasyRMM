# feat/compliance-rest (package P1, final wave): notes for the changelog

Based on `origin/release/1.0.0-rc.14`. Migration: `96401_compliance_fix_guard_lift.sql` (the integrator renumbers).
ADRs amended: 0078 (part 3), 0082, 0074, 0077, 0065. All amendments say "decided in review".

## What was built

- **Selected packs everywhere.** One SQL condition (`compliance.SelectedSQL`) limits the org, site and computer summaries
  (the site Compliance card), the Devices list column and its "failing" filter, and the new Compliance report to the
  controls of the packs the organization selected. No pack selected means no limit.
- **Compliance report** (one row per computer; the shared score, stale by the organization's window) and a **Disks report**
  (one row per disk, ADR-0065). Both in the Reports page, CSV, audit on export like the others.
- **Devices list and group page columns and filters:** Compliance, Defender (ADR-0074) and Backup (ADR-0077), read from stored
  results and snapshots, shown only to who holds the module's view permission on the computer.
- **Typed agreement lifts a lock-out guard item by item** (firewall two-step, lockout exposure, domain controller): server
  (`fix/guards.go`, `lifts` on the apply request, migration for `lifted_guards`, audit), console (fix dialog).
- **Winmod executor in the scan.** Controls with `executor: "winmod"` are judged from the module's stored result for the
  controller the Active Directory module chose (`activedirectory.Service.Chosen`, wired in `app.go`). Two new controls:
  `win.ad.fsmo-roles`, `win.ad.services-running`, in the `win-domain-controller` profile.
- **OSCAL assessment plan** (`oscal-ap`, 1.2.3 schema vendored and pinned); the results' `import-ap` and the bundle now agree.
- **Pack manifest signing writer:** `packlint -genkey`, `-sign`, `-verify`; empty `manifest.sig` placeholder in the tree.
- **Posture checks that needed agent collection (ADR-0082):** Secure Boot, TPM, privileged accounts, insecure accounts,
  inactive accounts. Agent collects (`agentproto.SecurityFacts` in the inventory, Linux and Windows), the server cleans and
  judges. Five new posture controls with weights an organization can change.
- **Packs itemised:** ISO/IEC 27001 clauses 4.1 to 10.2 (30), Essential Eight maturity level targets (24).
- Fixed in passing: the fix queue read the domain controller role as `active_directory`; the device role is `ad_ds`.

## Proven where

- Go unit tests for everything above; integration tests (PostgreSQL) for the Devices list columns and filters, the Compliance
  and Disks reports, the guard lift (fix queue), the winmod scan with a fake controller source, the posture controls reading the
  inventory, `Chosen`, and the assess/engine/complianceapi suites (all passed). Vitest for the cells, the fix dialog lift and the
  reports list. Playwright was not run (no new spec).
- **Windows agent collection (Secure Boot registry, TBS TPM, NetUserEnum, NetLocalGroupGetMembers) is proven only by
  `GOOS=windows go vet` and by tests of the pure judgement.** It has not run on a real Windows computer. The Linux collection
  runs against a fake root directory in tests, not on a real host.
- Nothing was run against the vCenter VMs.

## Not done, and why

- **PCI DSS sub-requirements:** not itemised; the numbers are not in a source in the repository and the pack's licence review
  is open (owner item), so they would be from memory.
- **Fixes for domain controller controls and the BitLocker fix:** not built. A domain controller fix needs a winmod write action
  under the fix queue's agreement and ADR-0073's protected-account guard; the BitLocker enable keeps its own flow with the
  escrow on the computer's page.
- **Guards that are not switches of the hardening script** (deny-logon rights, disabling or renaming an account, the 30-day
  evidence for the built-in Administrator) cannot be lifted: the script has no switch for them.
- The winmod executor reads the module's stored result and starts no module job; a fresh read is the module's own schedule.
- Inactive accounts are not collected on Linux (no portable last sign-in record).
- Pack signing: the key holder and the release script's step are the owner's (C); `manifest.sig` in the source tree is empty.
- Thresholds of the privileged accounts control (5 sudo, 3 and 6 Windows administrators) are decided in review, not from a standard.
