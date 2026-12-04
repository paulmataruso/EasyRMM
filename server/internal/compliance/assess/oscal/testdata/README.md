# Vendored NIST OSCAL JSON schemas

`oscal_ssp_schema.json`, `oscal_poam_schema.json`, `oscal_catalog_schema.json`, `oscal_profile_schema.json`,
`oscal_assessment_results_schema.json` and `oscal_assessment_plan_schema.json` (NIST's `oscal_assessment-plan_schema.json`) are NIST's OSCAL 1.2.3
JSON schemas, unchanged, from https://github.com/usnistgov/OSCAL/releases/download/v1.2.3/ (a U.S.
government work, public domain; v1.2.3 was released 2026-08-07). The tests pin their SHA-256 and fail if one
changes. To move to another OSCAL version, amend ADR-0078, change `Version` in `oscal.go`, vendor the new
schemas and update the checksums in `oscal_test.go`.

| File | SHA-256 |
|---|---|
| `oscal_ssp_schema.json` | `99b1bee2df5604a7d4f1faeab43148e0bd4c4a1f513cd0d2d0c7896aa216a1e7` |
| `oscal_poam_schema.json` | `f4fd94487408a9589954b5b92d88965c984d4f79b85365cc574b860898759437` |
| `oscal_catalog_schema.json` | `ab95836e9e8dfeb6fde80007f6cc76fa3192f595d427c751a3f3923c3f474fc2` |
| `oscal_profile_schema.json` | `7c5ff5a92683b6a80ce6a3474dea04e0ea8680a4ecb60702ffa08ebfc677e6cb` |
| `oscal_assessment_results_schema.json` | `4034e2032332dbf597e59e0646ec16c2c31df992962490371e91f47b219ff42c` |
| `oscal_assessment_plan_schema.json` | `ea687b9d0ab1d84c9cb11ee0a5e22b17956fe892ee93f5acca937bef81d23ea2` |
