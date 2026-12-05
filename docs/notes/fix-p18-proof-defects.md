# Fixes for the defects the rc.18 proof run found

Branch `fix/p18-proof-defects`. Evidence: the proof run of 2026-12-05 (rc.18, test domain DC `EASYRMM-DC`, DC2).
Migration: `98300_p18_proof_fixes.sql` (renumbered at integration).

For each defect: the cause, the fix, and where it is proven. "Real DC" means the test domain's controller (172.16.0.73) with
the generated script run as SYSTEM through a scheduled task, as the agent runs it; everything staged in
`C:\Windows\Temp\EasyRMM-p18fix-*` and removed afterwards.

## 1. `active_directory.user_list` fails at 20,000 accounts

- **Cause.** Confirmed: the controller's LDAP policy `MaxTempTableSize` is 10000 (`ntdsutil "ldap policies"`). The sorted
  virtual list view is built in a temporary table of that size, so past 10,000 results the controller refuses the view with
  "The server does not support the requested critical extension".
- **Fix.** `user_list` tries the view first. When the controller refuses it ("critical extension") it reads the container with
  the plain paged search (page size 1000, no sort control, which has no such limit), sorts by account name in the script and
  cuts the page after the same cursor. The 20,000 bound is kept on both paths (`too_many`). Domain policy is not changed.
- **Slow `match`.** The cause was in our script: `match` was checked client-side on every row, after the whole container was
  read in view batches. It is now part of the directory filter: prefixes on `sAMAccountName`, `name`, `userPrincipalName`,
  with every character but a letter or a digit written as a hex escape, so the typed text can only be a prefix and cannot
  change the filter. The AST rule "a filter is never built from a value" is kept: the filter is built in a function from an
  escaped value; the check passes.
- **Proven.** Real DC with 20,000 users in `EasyRMM-Test/Bulk` (created by ADSI, deleted with the OU afterwards): first page
  `p18bulk00001..00200`, next `p18bulk00200`, page after it `..00201..00400`, last page `19901..20000` and `next` null, all with
  `scanned 20000`, 11 to 12 s a page; a subtree of 20,002 users answers `too_many`; `match` `p18bulk19999` returns in 7 s
  (was 35 to 48 s); a domain-subtree `match` with 9 hits `3 s`. Go test: `TestUserListFallsBackWhenTheViewIsRefused`,
  `TestUserListMatchIsAnEscapedDirectoryFilter` (`server/internal/winmod/activedirectory/scripts_defects_test.go`).

## 2. `group_policy.pref_set` drops the last character of a text value

- **Cause.** On Windows Server 2025 `Set-GPPrefRegistryValue` writes a String or ExpandString value one character short
  (`one` becomes `on`, `x` becomes empty) into the GPO's `Registry.xml`, and `Get-GPPrefRegistryValue` drops one more when it
  reads, so the product's own read-back could not see it. Other types are exact. Measured on the real DC with throwaway GPOs.
- **Fix.** Text preferences are read from the GPO's own `Registry.xml` (read only), in `Get-RegEntry` (before and after of
  `pref_set` and `pref_remove`) and in a new check inside `pref_set`: after the write the stored text must equal the requested
  text. A value that is one character short is removed and written again with one more character, which the cmdlet drops;
  it is checked again. If it is still not exact, nothing is reported as set: the new entry is removed (when there was none
  before) and the script answers `value_not_stored`. No file in SYSVOL is written by the product.
- **Proven.** Real DC: `one`, `abcdef` (over an existing value) and an ExpandString `x` end up exact in `Registry.xml`;
  a DWord is unchanged. Go tests: `TestPrefSetVerifiesTheStoredText`, `TestPrefReadsOfTextComeFromTheGposFile`
  (`server/internal/winmod/grouppolicy/pref_text_test.go`). The refusal path is covered by the script-order test only (the real
  cmdlet always accepted the extra character).

## 3. Firewall rule plan answers 500 when a rule is added

- **Cause.** The plan's diff is stored as jsonb. `diffFile` decoded `Machine/registry.pol` (UTF-16 text) as if it were text, so
  every character was followed by a NUL, and PostgreSQL refuses `\u0000` in jsonb: the insert failed, and only the server log said
  why. Updating or removing paths never got as far as the insert in the proof.
- **Fix.** A `.pol` file is listed as one line per entry (`key\value = data`); any other file that decodes with a NUL is
  shown as `(binary file)`.
- **Proven.** Go tests `TestFirewallPlanDiffHasNoNul`, `TestDiffFileNamesBinaryFiles`
  (`server/internal/winmod/grouppolicy/firewall_plan_diff_test.go`); the first failed before the fix (the diff held `\u0000`).
  The plan route itself needs a GPO read on a running server and was not repeated on the real DC.

## 4. Group Policy changes answer `approval_required`; the backups list is empty

- **Cause.** Every change drops all the module's snapshots of the controller (ADR-0073). The approval gate fails closed for a
  GPO it has no `gpo_get` snapshot of ("linked at the domain root"), so the second change in a row asked for a second person,
  and the backups list found the controller's domain only in the `group_policy.status` snapshot, which the change dropped too.
  The console re-reads the open GPO after a change, so it normally hides both; an API client, or a quick second click, does not.
- **Fix.** (a) `gpo_link_state` (new table): each `gpo_get` result keeps where the GPO is linked, apart from the snapshots;
  it is used for up to an hour and is dropped by a change to the GPO's links or by deleting it. A content change right after a
  change therefore needs no new read. (b) A GPO nobody read still fails closed (decided in review), but the answer now says what
  to read: "Read the GPO first (group_policy.gpo_get with its id; the console does this when the GPO is open) ...". The console's
  wording choice still works (the text keeps "the domain root"). (c) The list of backups takes the domain from the controller's
  newest backup when there is no status snapshot.
- **Proven.** Integration tests `TestSecondChangeNeedsNoNewRead`, `TestBackupsListNeedsNoStatusRead`
  (`link_state_integration_test.go`), run against PostgreSQL; the existing approval tests pass.

## 5. A saved query with `sensitive: true` reads back `"sensitive": false`

- **Cause.** `ReadEventlogResult` never set the `Sensitive` field of its view, so every result said false. A test asserted it
  with a wrong `&&`/`||` precedence, so it never failed.
- **Fix.** The view takes the flag from the job's input through a new security-definer function
  `easyrmm_eventlog_run_sensitive` (the application role cannot read `job_inputs`); a run with no input to say is sensitive when
  its result is kept, as the permission check already treats it. The test assertion is fixed and a non-sensitive query is
  checked to read back false.
- **Proven.** `TestEventlogSensitiveResultNeedsThePermissionAgain`, `TestEventlogResultIsCheckedRedactedKeptAndRead`
  (`server/internal/jobs/eventlog_integration_test.go`).

## 6. A healthy idle replication pair warns after 15 minutes

- **Cause.** `health_read` compared the last success with a fixed 15 minutes. Inside a site the directory replicates on change
  and, when nothing changes, once an hour; between sites it follows the site link's interval (180 minutes by default).
- **Fix.** A partner is late after twice its interval: 2 hours inside a site (the partner's site is read from its connection
  DN), twice the largest `ReplicationFrequencyInMinutes` of the site links between sites. A failing link still shows as a
  failure (critical). Closed hours of a site link schedule are not modelled; the doubling is the margin.
- **Proven.** Real DC, same idle healthy pair (last success 23 minutes before): the old script says `warning`, the new one `ok`.
  Go test `TestHealthReadReplicationLagFollowsTheLinkSchedule`. Inter-site was not run (the test domain has one site).

## 7. DHCP `failover_create` after the grant still failed until the tickets were purged by hand

- **Cause.** Kerberos tickets of the SYSTEM logon session live for hours, so a grant just made to the computer account is not in
  the tickets it already holds; the partner keeps refusing until they are renewed.
- **Fix.** `failover_create`, `failover_remove` and `failover_replicate`: when the partner refuses, the script runs
  `klist -li 0x3e7 purge` once and repeats the call; only a second refusal answers `partner_access_denied`, and its message no
  longer asks for a restart (it says the tickets were cleared and the grant may not have reached the partner yet). ADR-0076
  amended.
- **Proven.** Real DC, as SYSTEM: `klist -li 0x3e7 purge` takes 16 tickets to 0, exit 0; the real `failover_create` with a
  first attempt forced to fail with "Access is denied" purged, retried and created the relationship with DC2 (scope
  10.250.250.0, no authorization, no activation); `failover_remove` ended it and the lists were empty again. The genuine
  "grant not yet in the tickets" case was not recreated (it needs the grant removed from a group outside `EasyRMM-Test`).
  Go test `TestFailoverActionsPurgeTicketsOnceAndRetry`.

## Not done

- The AST check (`check-winmod-ast.ps1`) was run in a PowerShell container and passes; `check-winmod-commands.ps1` needs
  Windows metadata and reports only its usual environment noise on Linux.
- Nothing in `web/src` changed.
