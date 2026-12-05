# fix/p19-proof-defects

Five defects found by the rc.19 real-machine proof run. Each was fixed at its cause, with a test that fails without the fix.
Real-machine checks ran on the test domain (DC 172.16.0.73, DC2 172.16.0.83, Windows 11 172.16.0.74), inside OU `EasyRMM-Test`
only, with scripts staged in `C:\Windows\Temp\EasyRMM-p19fix-*` (removed afterwards). The product's own scripts were run
directly (as the agent runs them, as SYSTEM for `user_list`); the console and the server routes were not redeployed, so the
route-level behaviour is proven in the integration test, not on the test domain.

## 1. `user_list` rescanned the whole container on every page

* Cause: the rc.19 fallback past `MaxTempTableSize` read every account with a plain paged search and sorted them in the script,
  on every call (14 to 44 s a page at 20,000 accounts, 35 minutes a walk).
* Fix: one search per read, sorted by `sAMAccountName`, with the range filter `(sAMAccountName>=cursor)` and a size limit of one
  batch. The range is on an indexed attribute, so the directory walks the index in order and builds no temporary table at any
  size. Nothing is kept between pages, so nothing needs a cache folder or a clean-up, and an account added or removed between
  two pages moves nothing (the cursor is a name, not a position). The `too_many` bound and the virtual list view are removed;
  `scanned` is the rows the call read. The disabled, never-logged-on and locked states are pushed into the directory filter
  (locked as a superset; the row check stays exact).
* Proof: 20,000 accounts in `EasyRMM-Test/Bulk`. One page of 200: about 3 to 4 s end to end, of which about 3 s is the fixed start
  (PowerShell, module, domain read) every action pays; 200 rows add under 0.5 s; the search itself 0.2 to 1 s. Walk of all 100
  pages: 20,000 distinct names; with one shown account deleted, one account ahead deleted and one added ahead of the cursor
  between pages, the walk returned exactly the expected names. Previous: 20.7 s average a page, 35 minutes a walk.
* Test: `TestUserListReadsOnlyFromTheCursor`, `TestUserListStateFilters` (scripts_defects_test.go).

## 2. `match` did not cover last name, first name or display name

* Fix: `match` is `(|(anr=<escaped>)(userPrincipalName=<escaped>*))`. `anr` is the directory's ambiguous name resolution on
  indexed attributes (account name, name, display name, first name, last name; "first last" too). The text is escaped as before:
  every character but a letter or digit becomes its hex escape, so a typed `*)(objectClass=*` finds nothing and changes no filter.
* Proof: on 20,000 accounts a last name (`Fixsur777`) returned its 11 accounts, `Given5 Fixsur5` ("first last") matched, the
  injection string returned 0; each under 1 s in the directory.
* Test: `TestUserListMatchCoversNamesAsAnEscapedDirectoryFilter`.

## 3. A firewall rule on a GPO with no `registry.pol` was not stored

* Cause: the import takes from a backup only the files its `Backup.xml` lists, and the side's extension list from there too. A new
  `registry.pol` written into the work copy was ignored (`verified:false`).
* Fix: `backup_edit` lists a new `Machine` or `User` `registry.pol` under the Registry extension in the work copy's `Backup.xml`
  (`FSObjectFile` with `Location`) and adds `[{35378EAC...}{D02B1F72...}]` (user side `D02B1F73`) to `MachineExtensionGuids` or
  `UserExtensionGuids`, sorted, before the import. The import then writes the file, `gPCMachineExtensionNames`, `versionNumber` and
  `GPT.INI` (65537).
* Proof: the unfixed import left no file on SYSVOL and an empty `gPCMachineExtensionNames`; with the fix the real generated
  `backup_edit` script returned `verified:true`, the file was on SYSVOL, the DS and `GPT.INI` versions agreed. After linking the GPO to
  `EasyRMM-Test`, `gpupdate` on the Windows 11 computer: `gpresult` lists the GPO and the rule is in the active store
  (`GroupPolicy` source, inbound allow).
* Test: `TestEditListsANewRegistryPolFileInTheBackup`.

## 4. `gpo_get` showed `links: []` for a linked GPO

* Cause: only `reportLinks` was filled. Fix: `links` is built from the GPO's report in the list's shape (target, kind, enabled,
  enforced, order), through a shared helper that also serves item 5.
* Proof: a GPO linked to `EasyRMM-Test` and to its child OU `Bulk`: `links` held both, with the right DNs and orders.
* Test: `TestGpoGetFillsTheLinks`.

## 5. A change after `link_add`, or `gpo_delete` after `link_remove`, needed a fresh `gpo_get`

* Fix: `link_add` and `link_remove` read the GPO's report after the change and return `linksSensitive`; the result hook keeps it in
  `gpo_link_state` (no migration). `link_order`, `link_enabled` and `link_enforced` do not change where a GPO is linked, so they
  leave the row; `gpo_delete` drops it.
* Proof: the real scripts returned `linksSensitive:false` after `link_add` and `link_remove` on the test OUs. The integration test
  `TestSecondChangeNeedsNoNewRead` runs the route: a rename after `link_add` (unlinked from sensitive places) runs with no read, a GPO
  linked at the root is held without saying "read first", and `gpo_delete` after `link_remove` runs. It fails without the hook change.

## Not done or not proven

* A link at the domain root, the Domain Controllers OU or a site was not made on the test domain (outside `EasyRMM-Test`); the
  sensitive flag for those paths is proven by the unit and integration tests, and by `gpo_get`'s existing logic that the helper reuses.
* The fixed start of every winmod action (about 3 s) is not part of this fix; a page is that plus under 1 s.
* The locked, password-expired and stale states still check each row (they are computed); locked is narrowed by `lockoutTime`.
