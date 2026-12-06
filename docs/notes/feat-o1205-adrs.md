# feat/o1205-adrs (WP0)

## What changed (for the changelog)
- New ADRs, status "Proposed, being built": 0101 (firewall library, editing, inbound policy wizard, and the
  keep-or-revert contract), 0102 (SSH on Linux), 0103 (AD CS backup and restore).
- Dated "Amended 2026-12-05" sections on ADR-0051, 0054, 0073, 0076, 0081, 0089, 0090 and 0099.
- Three ADR README rows. No code, no migrations.

## Proven
- Link check: every relative `.md` link in 0101-0103 resolves. Action tables copied from plan sections 3.7, 4.4, 5.5.

## Decided in review
- ADRs are cut from the plan (revision 2) text; critic reference codes were removed. The keep-or-revert contract
  lives in ADR-0101 and the other two cite it.
- Owner Q1 and Q2 are recorded as owner answers; all else is marked decided in review.

## Not done
- Corrections from later packages are not folded in; the integrator does that.
