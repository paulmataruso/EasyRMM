# Notes for the integrator: feat/compliance-frameworks

## Changelog lines

- Compliance: four more indicative framework packs, each written in EasyRMM's own words with control numbers only: PCI DSS 4.0.1
  (63 requirements), ISO/IEC 27001:2022 Annex A (93 controls), the Essential Eight (8 strategies, no maturity scoring) and Cyber
  Essentials (5 themes as 22 items). Mappings reuse the existing Windows and Linux controls and are `related` only.
- All four are `review_state: needed`, so a commercial build refuses them until the standards' terms on referring to them are read.

## What was done and proven

- Packs: `server/internal/compliance/content/packs/{pci-dss-4,iso-27001-2022,essential-eight,cyber-essentials}-indicative.json`;
  one source entry each in `sources.json` (licence ORIGINAL, review needed, public URL, licence note); manifest and NOTICE regenerated
  with `packlint -update`.
- No new controls and no new fixes: so the existing risk tiers apply unchanged (T2 and T3 fixes show their warning and need the
  typed agreement per item, ADR-0078). No migration (`942xx_` not used): packs load from the embedded content.
- Proven by tests only: `packlint` clean, `go test` of packs, content and packlint, gofmt. Per-pack tests check counts, id form, titles of
  12 words or fewer, no text, related-only mappings, organisational items unmapped, technical items marked `no_check_yet`.
  The PostgreSQL integration tests were not run here.

## Not done

- Linux baseline: already shipped (`linux-server-baseline`, 115 controls); nothing new was needed.
- Network-device baselines: not built. No control can read a router or switch today (checks run through the agent); it needs an
  executor that reads a device's configuration over SSH or SNMP, which is a separate design.
- Essential Eight maturity levels 1 to 3 are not itemised; PCI DSS sub-requirements below the second level and ISO clauses 4 to 10
  are not listed.
- Review: the four standards' terms on referring to them are unread; mapping review is "pending second-person review".
