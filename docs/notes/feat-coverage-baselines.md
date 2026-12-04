# Notes for the integrator: feat/coverage-baselines

## Changelog lines

- Added: two Linux baselines for the compliance engine, one for Debian and Ubuntu and one for RHEL, Rocky, Alma and Fedora
  (`linux-debian-ubuntu-baseline`, `linux-rhel-baseline`). Each is the whole Linux control library without the other family's
  mandatory access control (AppArmor on Debian and Ubuntu, SELinux on the RHEL family), so a computer is never marked down for a
  check that cannot apply to it. The fixes keep their tier warnings and the typed agreement (ADR-0051, ADR-0078).
- Added: DISA STIG packs for Ubuntu 24.04 (V1R6, 194 rule ids) and RHEL 9 (V2R10, 447 rule ids), ids only, with EasyRMM's own
  titles. 62 and 106 rules are mapped, as "related", to EasyRMM's own Linux controls; the rest say `no_check_yet`.
- Added: a new attributed source, ComplianceAsCode/content (BSD-3-Clause), in `sources.json` and `NOTICE.generated`.
- Coverage floors: see the end of this file.

## Where the content came from

| Source | Licence | What was used |
|---|---|---|
| DISA STIGs for Ubuntu 24.04 and RHEL 9 | U.S. government work, public domain | rule ids only |
| ComplianceAsCode/content, `controls/stig_ubuntu2404.yml` and `products/rhel9/controls/stig_rhel9.yml` | BSD-3-Clause (attribution required) | which rule names each STIG id is about, to place it; no text |
| `controls/linux.json` (ADR-0051 hardening checks) | ORIGINAL, written by EasyRMM | all checks, unchanged |

No CIS Benchmark content is used. Every mapping row records author, date, method, both sources and the class
(`ATTRIBUTION_REQUIRED`) in `mapping_defaults`. `scripts/compliance/gen-linux-packs.py` writes the packs and profiles; the two
YAML inputs are pinned by SHA-256 in the script. Then `go run ./server/cmd/packlint -update` rewrote `manifest.json` and
`NOTICE.generated`. `packlint` is clean for dev and for the commercial edition (for the new files).

## Proven

- `go test ./server/internal/compliance/...` and `./server/cmd/packlint`: the new packs parse, validate, pass the commercial check;
  the profiles' controls exist, never hold the other family's access-control checks, and every fixable control carries its tier's warning.
- Not proven on a real computer: no Debian or RHEL computer was scanned with the new profiles (the scan itself is the existing engine; it
  filters on `os`, so the `family` field in a profile's platform is a label, not a filter).

## Not done

- A distro filter in the scan: a Debian profile picked for a RHEL computer is not refused. Left for a later slice.
- ANSSI-BP-028 (Etalab Open Licence 2.0) and other distros' STIGs (Ubuntu 22.04, RHEL 8) were not added.
- Most STIG rules (audit rule per syscall, password quality, file ownership) have no EasyRMM control yet; they are marked `no_check_yet`.
- Coverage floors, part 1 only partly done. The full `make test-integration` was not run here (the host was loaded; the `docs` test
  binary timed out at 8 minutes on a shared machine). Measured on its own with the integration tag: `auditfwd` 86.6% against 88 (two restore
  tests need the CI container names and failed here, so the true number is higher); I added `TestRelpSessionOpenAnswers` (RELP open/serverclose/
  late reply/drop). `updater/cmd/easyrmm-updater` 75.5 against 75: not raised. `keystoreapi` is covered by tests in other packages
  (`-coverpkg=./...`), so it cannot be measured alone; `docs` was not re-measured after the rc.14 coverage tests merged. No floor was changed.
  Next step: one CI run of the integration job on this branch, then raise whatever is within a point.
- Packs still say `review_state: none`; "pending second-person review" stays on every mapping.

## Second round (2026-12-04)

- Scan filter: a profile whose platform has a `family` (debian or rhel) only scans Linux computers of that family, read from the
  computer's OS description (`scan.Family`); a computer whose family cannot be told is scanned, not refused on a guess. When no chosen
  computer fits, the scan is refused with "This profile is for ... Linux computers, and none of the computers in scope runs one."
  Tests: `scan/family_test.go`, `engine/family_integration_test.go` (passes against PostgreSQL).
- More packs: DISA STIG for Ubuntu 22.04 (V2R8, 188 ids, 60 mapped) and RHEL 8 (V2R9, 372 ids, 90 mapped), and ANSSI-BP-028 v2.0
  (80 recommendation numbers with headings, 17 mapped), all from the same pinned ComplianceAsCode files. ANSSI is a new source,
  `anssi-bp-028`, class ATTRIBUTION_REQUIRED (Licence Ouverte / Etalab 2.0); a second person confirms the licence line before a commercial
  release. Rhel/Ubuntu profile counts in the engine's integration test are now 8 profiles, 18 sources.
- Coverage on GitHub: `ci.yml` has `workflow_dispatch`; run 47233563207 on this branch. Its Integration job failed on two tests that are
  not about this branch (`TestDefinerSearchPathMigration`: migration 169 needs `CREATE TEMP` permission, and the updater's
  `TestRequestsCommand`: exit 1 on the runner) and so never ran `check-coverage.sh`; I ran the script on the uploaded
  `coverage.txt`. Below floor: `jobsapi` 89.9/90, `agent/cmd/easyrmm-agent` 74.8/75, `keystoreapi` 84.7/85. Within a point: `app` 81.0/81,
  `docs` 90.1/90, `updater/cmd` 75.0/75, `agent/hardware` 97.1/97, `easypatchapi` 95.3/95, `agents` 87.5/87.
- Added tests for them: the credential export two-person flow through the API (`credential_export_approval_api_integration_test.go`),
  a bad-id and bad-body table over the registry, event log and winmod routes (`jobs_bad_input_api_integration_test.go`), and
  `pinJobKey` (`pinjobkey_test.go`).
