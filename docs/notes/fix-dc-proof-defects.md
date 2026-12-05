# fix/dc-proof-defects

Fixes for the four defects the two-controller proof found in rc.16 (ADR-0075 and ADR-0076 amended 2026-12-05, decided in review).

## What changed (for the changelog)

* **AD replication health.** `health_read` counts only `Get-ADReplicationFailure` records with `FailureCount` above 0. A link that healed no longer keeps replication "critical" for hours. `oldestFailureAt` is the earliest first-failure time among live failures only.
* **DHCP failover and the partner server.** `failover_create`, `failover_remove` and `failover_replicate` now answer `partner_access_denied` when the partner refuses the computer account, naming the account (`DC1$`), the "DHCP Administrators" group, and the partner. Before, the operator saw "CimException". The list and every other DHCP action are unaffected (they use only this server).
* **`user_list` paging.** One sorted LDAP search with a virtual list view starting at the cursor; a page costs about the page, not the container. The 20,000 `too_many` bound, `scanned`, `next` and the result shape are unchanged. The bound now comes from the view's total.
* **Stale controllers.** The domain list marks a controller `stale` when it is offline and unseen for 7 days or replaced by a same-named controller seen later. The console labels it "(stale record)" and does not count it; selection never picks it.

## Decision: no grant action

ADR-0076 says rights are the computer's, failures are shown and not worked around, and no credential is kept. Granting needs a domain right, so no DHCP action was added. The grant is the existing `active_directory.group_add_member` (step-up, audit, one-request credential). Amended in ADR-0076, decided in review.

## Proven where

* Go tests (fail without the fix): `activedirectory/scripts_defects_test.go` (health_read filter, user_list uses the view, stale marking and selection), `dhcp/failover_test.go` (typed error in the three scripts, none in the list). Vitest: `adCard.test.tsx` (stale label and count). Script pins regenerated (`gen.sh`; dhcp pins by sha256).
* Real controller (172.16.0.73, own staging folder, deleted): `user_list` run in Windows PowerShell 5.1 with `scope=subtree`, page size, cursor, `state`, `match`, a one-entry batch (multi-batch continuation), an empty container: right rows and cursor, total 4 matches `Get-ADUser`. `health_read` runs (replication `could_not_run` over a WinRM session, same as before the change; the filter was run on synthetic records). Partner refusal reproduced across the double hop to 172.16.0.83: category `PermissionDenied`, `WIN32 5`; the match fires; an unknown server (`WIN32 1722`) does not. The repo's AST check ran on the changed scripts on the controller: no findings.
* PowerShell cannot run in this repo's CI machine here, so the Windows-side behaviour is proven only by those reads.

## Not done

* 20,000-account timing was not re-run (it needs a large test OU; the controllers were read-only). Expect one batch of 400 per page.
* A real `failover_replicate` with the account granted, and how long a grant takes to reach the computer (Kerberos ticket renewal), were not run.
* `match` and non-`all` states still read forward from the cursor until a page is full (filters are applied in the script).
