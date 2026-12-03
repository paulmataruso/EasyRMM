# Notes for feat/compliance-rest (ADR-0078, the framework packs and the open items), for the integrator

## Changelog lines

- Compliance: new framework packs. NIST SP 800-53 Rev. 5 (the 177 base controls of the moderate baseline), NIST Cybersecurity Framework 2.0 (106 subcategories) and SOC 2 trust services criteria (38 criteria by number, with EasyRMM's own wording; held for review like GDPR and the CIS cross-reference). Settings on a computer are tied to an item only where they bear on it; everything else is for a person to show.
- Compliance: the 297 assessment objectives of NIST SP 800-171A are in the 800-171 and CMMC Level 2 packs. A scan decides only the objective a control directly shows (for example "the lockout policy is implemented").
- Compliance: OSCAL moves from 1.1.2 to 1.2.3 (the current release). New: **Download OSCAL catalog** for each framework of public documents that EasyRMM ships.
- Compliance: **Keeping records** in the Compliance tab sets how long records are kept (6 years by default). A person who may approve can remove older results and superseded or expired evidence, after a confirmation and a step-up; it is written to the audit log.
- Compliance: the security score of the Devices page is shown on the organization's tab, the site's card, a computer's Compliance tab and each framework.

- Compliance: **Download OSCAL profile** (800-171 Revision 2, CMMC Level 2 and Level 1; it imports the catalog file, CMMC controls carry a `level`), and an **Assessment results (OSCAL JSON)** export on every CMMC/800-171 assessment, one finding per objective that has a determination. All validated against NIST's OSCAL 1.2.3 schemas.
- Compliance: a requirement whose old whole-requirement determination no longer counts (it now has objectives) shows **Needs a determination per objective** in the requirements list and its panel, with **Copy "met" to each objective**: it copies the old determination to each objective that has none, as a starting point, and is audited (`compliance.objective.copy_whole`). Nothing is overwritten or deleted. No migration (the `929xx_` prefix was not needed).

## What was proven, and where

- Go unit tests: pack loading and validation (`packs/frameworks_test.go`, `packs/packs_test.go`), the 297 objectives and their spot checks, the three new packs' shape and honesty rules (an unmapped item is organisational or `no_check_yet`; mappings are `related`; SOC 2 is `needed` and quotes nothing), packlint's new refusal, OSCAL catalogs validated against NIST's 1.2.3 catalog schema for six frameworks (`oscal/catalog_test.go`), the SSP and POA&M against the 1.2.3 schemas, control-id tokens, reading order, `ScoreView`.
- Go integration tests against PostgreSQL 18 (`-tags integration`): loading the packs and objectives (`engine`), the scan deciding only one objective of 3.1.8, the catalog export with its audit row and permission/licence refusals, the retention preview and purge (step-up, counts, the latest result kept, evidence rules, audit row, triggers still refuse a delete outside the purge), retention settings (default 6, kept on a save that leaves it out, 1 to 50), summaries and a framework carrying the score.
- Web: 1221 vitest tests pass; new ones for the score, the catalog link, and the retention card (save, range, preview, confirmation, permission).
- Part 2: OSCAL profile (three packs) and assessment-results validated against NIST's 1.2.3 profile and assessment-results schemas, vendored unchanged at pinned SHA-256s (`oscal/profile_test.go`); integration tests against PostgreSQL 18 for the profile export (audit row, permission, refusals), the results export, and the copy (marker appears, an objective's own call kept, audit row, repeat refused, whole-only requirement refused, technician refused); route test; web tests for the marker, the one-click copy, viewer sees no button, the profile link and the new export link.
- Only in tests: nothing was run on a real computer or the owner's host. The score and purge were not seen in a browser against a live server.

## Not done, or needs the owner

- **Manifest signing of packs: not built.** The ADR says how a pack is verified (ed25519 over `manifest.json`, verified at load, built since C1) but not who holds the release key, how the release script writes `manifest.sig`, or how a customer pack is shown. Code signing is on hold, so this waits for that decision.
- **SOC 2 is not visible in the console** (nor are GDPR and CIS): the console hides a framework whose review is pending. It loads in a dev build and appears when `review_state` is cleared with a reference.
- The baseline list, the CSF subcategory titles and every mapping were written by EasyRMM and say "pending second-person review" in their provenance. The 800-53 list is read from NIST's published OSCAL profile; the mappings are judgment, and the SOC 2 mapping in particular wants a person who knows the criteria.
- The marker and copy are for drafts only; approved assessments are frozen and unaffected. A scan-sourced whole-requirement row is not offered for copying (the next scan decides the objectives). The old `*` row stays in the database.
- OSCAL assessment-results names `assessment-plan.oscal.json` in `import-ap` (the schema requires it); EasyRMM writes no assessment plan, and the file says so. An objective with no determination has no finding. The results and SSP refer to controls as `sp800-171r2_<n>`, so they match the 800-171 Revision 2 catalog and profile, not the CMMC ones.
- The CMMC rule's own retention period (owner decision 2) is still unconfirmed; 6 years is the ADR's default.
- SP 800-171A is the June 2018 edition, which NIST withdrew in favor of 171A Revision 3 (that assesses 171 Revision 3). Revision 2 and CMMC still use it.
- CMMC Level 1 has no objectives: its practice objectives are in the CMMC assessment guide, not SP 800-171A.

## Files

Packs and sources: `server/internal/compliance/content/` (packs, `sources.json`, `manifest.json`). Extractor: `scripts/compliance/extract-171a.py`. Server: `compliance/assess/{catalog,retention}.go`, `compliance/assess/oscal/catalog.go`, `compliance/engine/{engine,summary}.go`, `compliance/rollup/score.go`, `httpapi/complianceapi/`. Web: `web/src/pages/compliance/{ScoreLine,RetentionSetting,FrameworkResults,ComplianceTab,SiteComplianceCard,DeviceCompliance}.tsx`. Docs: ADR-0078 ("Built (compliance-rest)"), `docs/operations/compliance.md`. No migration was needed (`retention_years` has been in the table since C1).
