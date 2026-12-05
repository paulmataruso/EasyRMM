# feat/hyperv-adr (WP0)

## Built
* `docs/architecture/adr/0099-hyper-v-management.md`: the plan's section 1 draft, copied whole (catalogue, tiers,
  guards, alerts, UI). Status line set to Proposed, being built. One plan-only line ("Plan §3") replaced.
* ADR README line for 0099.
* ADR-0073: a Hyper-V row in the section 7 placement table, plus an amendment for `Invalidates`, `Wait`, `Quick`.
* ADR-0076: an amendment (graceful shut down and restart are tier 2; tools install follows ADR-0077).
* `docs/operations/hyper-v.md`: one heading per area; each later package fills only its own heading.
* `docs/security/rbac.md`: table rows and a module paragraph for the four permissions.

## Proven
* `python3 -I scripts/ci/check-md-links.py .`: 195 files, 0 broken links.
* The ADR catalogue is a verbatim copy of the plan's table, so they are equal. No tool counted them.

## Decided in review
* ADR status wording ("Proposed ... being built").
* rbac: `hyperv.view` and `hyperv.operate` from Technician up; `hyperv.manage` and `hyperv.destroy` from Site Admin up, as the plan's table says.

## Not done / for the integrator
* The ADR says "about 70 actions" in the summary and "73 more actions" in Consequences; settle the count and mark it
  Accepted when the module ships.
* Q-O1 (one audit row for a console session) and "P-L4" remain as written.
* Operations page sections say "Not yet written" until their packages land.
