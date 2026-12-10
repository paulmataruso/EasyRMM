# ADR-0103: Backing up and restoring a certificate authority

* Status: Accepted (2026-12-10). Built in 1.0.0-rc.37: the backup and restore scripts (`winmod/certauth/cabackup`), the service (`cabackups`), the routes and the CA backups view. Restore in place only; restore onto a rebuilt server is not built.
* Asked for by the owner (2026-12-05): "We should [have] full backup and restore of the Windows ADCS"; his answer to
  Q2: restoring a CA onto a rebuilt server comes in wave 2; first try setting up the AD objects as SYSTEM on a DC, and
  only if that fails use an Enterprise Admin credential from the keystore. This overturns, for backup and restore
  only, ADR-0076's "Never exposed" rule, decided in review. The rest is decided in review.
* Builds on: ADR-0076, ADR-0073, ADR-0081, ADR-0068 slice 5, ADR-0092, ADR-0099 and ADR-0101 (hostrun).
* Amends: ADR-0076 ("Never exposed": `Backup-CARoleService`, `Restore-CARoleService`, `certutil -importcert` and
  `-revoke` inside a restore, allowed in the separate `cabackup` package only; installing the role only inside a
  rebuilt-server restore); ADR-0073 (files out and in; `OfferedWithoutRole`).

## The boundary, in plain words

A backup **with the key** lets whoever holds the file and its password issue certificates as this CA. For an enterprise
CA, that means signing in as any account in the forest. Holding such a backup makes the EasyRMM server as sensitive as a
domain controller. So:
* including the key is a deliberate per-CA choice at tier 3, shown with this text;
* download and show-password of a key-bearing backup need `ca.manage`, step-up and a reason, and raise an alert to the
  organization's administrators;
* when the organization has the two-person rule on (`keystore_org_settings.two_person`, the existing rule for recovery
  keys and credential exports), they also need a second person's approval.

A "permission no built-in role holds" is not used: roles are fixed and cannot be granted in the console.

## Scope

| Item | When | Why |
|---|---|---|
| Turn backups on per CA: schedule, retention (1–90, default 14), **with or without the key: a forced choice**, local copies on the CA (0–3, default 1) | **Release D** | asked |
| Back up now; upload to the server; keep the newest on the CA | **Release D** |  |
| Verify: structural (no keystore) and key (keystore open) | **Release D** |  |
| Download (with the password when the keystore is open); show password | **Release D** | disaster recovery |
| Restore in place (database; optional configuration and template list), **revocations and issued certificates since the backup re-applied**, CRL number forward, SYSTEM task with a boot table | **Release D** | asked |
| Alerts: backup failed, backup overdue, key-bearing backup downloaded or its password shown | **Release D** |  |
| Organization "CA backups" page; restore onto a rebuilt server (spike, owner Q2) | **W2** | §F; Q2 |

### What a backup holds

| Part | How | Restored by |
|---|---|---|
| CA database and logs | `Backup-CARoleService -Path <stage>\ca -DatabaseOnly` (no password) or with `-Password` when the key is included | `Restore-CARoleService -DatabaseOnly -Force` |
| CA certificate and key | the `.p12` in the same call (key-bearing only); **a password is generated only then** | rebuilt-server restore only |
| CertSvc configuration (CRL and AIA URLs, policy and exit module settings, validity) | `reg.exe export HKLM\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration` | `reg.exe import` after checking every key path |
| CAPolicy.inf, CertEnroll | copied | rebuilt only; CRL republished instead |
| Templates | published list (`Get-CATemplate`) and each definition (LDAP, JSON) | list: `Add-CATemplate` for each that exists; definitions never |
| Manifest | CA name, type, thumbprint, **`CACertHash` history**, key provider, key included, host, OS build, DB size, **last CRL number**, backup time, files with SHA-256 | read before restore |

**Not included**: Web Enrollment, NDES and its RA keys, the OCSP
responder, custom policy or exit module binaries, and an HSM-held key (the backup is database-only and says so).

### Flows

* **Turn on** (`PUT /api/v1/devices/{id}/ca-backups/policy`): tier 3 with the key, tier 2 without. With the key it needs
  `canSeal` (org key exists).
* **Back up** (`certificate_authority.backup`, tier 1; scheduled by the system caller, **checked against
  `devscope.Allowed`** like `EnsureEscrowKey`).
  * Refusals: `ca_not_running`, cluster, `role_separation`, `low_disk`.
  * The parts land in the run's `files\` (WP-M2); the agent uploads them; the server stores them under
    `<data>/ca-backups/<org>/<backup>/` (0600).
  * The newest N backups also stay on the CA in `%ProgramData%\EasyRMM-CABackup\` (protected DACL, kept by uninstall).
    The live database is on the same disk under the same rights, so a local copy adds no exposure.
  * A `ca_backup` credential made for a job that ends without a backup (failed, expired after `SecretWait`) is deleted
    by the settle hook.
* **Verify:** structural (tier 1, no keystore: parts fetched to the CA via WP-M2 inputs, hashes, zip entries, database
  files) and key (tier 1, keystore open: the `.p12` opened with `EphemeralKeySet`, the thumbprint compared with the
  `CACertHash` list).
* **Download:**
  * `POST …/download-link` (tier 3, reason) returns a one-use link valid 5 minutes. **The GET also needs the same
    session**.
  * The zip is streamed. If the keystore is open, the dialog offers the password next to it.
* **Restore in place** (`certificate_authority.restore`, tier 3, typed computer name **and** CA name; **no keystore
  needed**).
  * Refused if the CA name differs, or if the backup's thumbprint is not in the installed CA's `CACertHash` list
    (`different_ca`; a CA renewed since the backup is accepted). Also refused: `os_older`,
    `crl_gap_too_large` (> 500, see step 9).
  * The starting script moves the fetched parts from `in\` into the task's protected folder, after a space check. It then hands off to the CA runner (HR primitives, root `CA`, task `EasyRMM CA restore <opId8>`).

**The restore's steps and what a boot does at each**:

| # | Step | On boot during it, or a failure |
|---|---|---|
| 0 | `prepare`: parts in place, hashes, `.reg` paths checked, gap computed | failure or boot: end `failed`; nothing changed |
| 1 | `collect`: from the **live** database, read certificates **revoked** since the backup time (serial, reason, date) and certificates **issued** since then (raw certificate); the last published CRL number; plus `_knownRevocations` (EasyRMM's own `certificate_revoke` audit rows since then, injected by the server) | redo (read only). **If the live database does not open:** the dialog showed this at preview, and the restore needs the typed acknowledgement "revocations made outside EasyRMM since <time> cannot be re-applied" |
| 2 | `safety_copy`: `Backup-CARoleService -DatabaseOnly` and a config export into the task folder | redo |
| 3 | `stop`: CertSvc start type recorded and set to **Manual**, then stopped (wait 120 s) | end `failed`; start type back; CertSvc started |
| 4 | `restore_db` | **roll back**: database and config from the safety copy, start type back, start |
| 5 | `restore_config` (if asked) | roll back |
| 6 | `start` | continue forward (start again) |
| 7 | `reapply`: `certutil -importcert` each issued-since certificate not in the database; `certutil -revoke <serial> <reason>` each revoked-since one not revoked (the revocation date becomes the restore time; the result says so) | continue forward (idempotent) |
| 8 | `templates` (if asked) | continue forward |
| 9 | `crl`: publish until the CRL number is above the pre-restore one (each `certutil -CRL` advances it by one; the spike confirms; the gap was bounded at step 0) | continue forward |
| 10 | `verify`: status, start type back to recorded, record `succeeded` | continue forward |

Rollback = stop, restore the safety copy (database and configuration), put the start type back, start, verify, record
`rolled_back`.

### Actions and tiers

| Action / route | Tier | Permission |
|---|---|---|
| backup policy set | 3 with key / 2 | `ca.manage` |
| `certificate_authority.backup`, `backup_verify` (both kinds) | 1 | `ca.manage` or system |
| download link, show password, delete | 3 | `ca.manage` (+ two-person for key-bearing where on) |
| `certificate_authority.restore` | 3 | `ca.manage` |
| `certificate_authority.restore_status` | 0 | `ca.view` |
| `certificate_authority.restore_rebuilt` (W2) | 3 | `ca.manage`; `OfferedWithoutRole` |

### Data shapes

* `ca_backup_policies`: `device_id` PK, org, site, `ca_name`, `enabled`, `schedule`, `include_key` (no default: set
  on purpose), `keep_count`, `local_copies`, `next_run_at`, `updated_by`, `updated_at`.
* `ca_backups`: `id`, org, site, `device_id` (`ON DELETE SET NULL`), `device_name`, `ca_name`, `ca_thumbprint`,
  `ca_cert_hashes`, `ca_type`, `host_name`, `os_build`, `include_key`, `key_provider`, `crl_number`, `backup_time`,
  `status`, `reason`, `job_id`, `run_id`, `parts`, `size`, `manifest`, `password_credential_id` (null without key),
  `structure_verified_at`, `key_verified_at`, `started_by`, `created_at`, `completed_at`.
* `ca_restores`: `id`, `backup_id`, `device_id`, `kind`, `status`, `journal`, `reapplied {imported, revoked,
  failed[]}`, `job_id`, `created_by`, `created_at`, `finished_at`.

### Console

* Certificate Authority tab → **Backups** (`CaView.tsx`): policy card (the forced key choice with the boundary text,
  schedule, retention, local copies, server disk used, last and next run, `KeystoreNotice`), Back up now, backups table
  with one `RowMenu` (Verify, Verify key, Download, Show password, Restore…, Delete). The restore dialog shows
  `collect`'s lists (to re-apply), options, typed names, and step-up. Progress comes from `restore_status`.

### Refused, and the rebuilt server (W2)

* Refused: HSM or non-exportable key (database-only backup), CA not running, clustered, role separation,
  `different_ca`, `os_older`, `crl_gap_too_large`, template definitions into AD, CDP/AIA edits on their own.
* **Rebuilt server (W2, owner Q2):**
  1. **Spike:** from the DC's agent as SYSTEM, can the CA's AD objects be pre-staged with the member server's computer
     account given rights? The objects are the Enrollment Services object, AIA/CDP containers and NTAuth (with
     `certutil -dspublish`). Then does `Install-AdcsCertificationAuthority -CertFile` as SYSTEM on the member server
     succeed?
  2. If yes, this two-agent flow is used, with no password.
  3. If not, an Enterprise Admin credential from the keystore: a dedicated `login` credential flagged for this use,
     opened with `ReadForJob` only for `restore_rebuilt`, sent as a `Secret` and used **inline** in the winmod run
     (never in a detached task, never stored on the host), with step-up and audit, plus two-person where the org has it
     on.
  4. The host name must match (`host_name_differs`). Standalone CAs need neither path.

### Test CAs

* **`easyrmm-test-ca`**: a new **member server** VM on vCenter in `easyrmm-test.lab` (static address on the test network,
  recorded in the proof notes; no DHCP there), running an enterprise CA `easyrmm-test-CA2`. Every C proof runs here
 .
* **`easyrmm-test-dc` (172.16.0.73)**: its `easyrmm-test-CA`, for C-1, C-5 and C-8 (W2).
* DC2 (.83) is not used.
* The owner's ad-certserver (172.16.0.38) is never touched. The runner holds an **allow-list of device IDs** pinned at
  start (the two above). Before every CA call it checks the device ID, the host name and the organization, and refuses
  everything else. A restore and any `Uninstall-*` also need a typed CA name match.

---

## Stage 0 corrections (decided in review, 2026-12-06)

- Backup passwords and the Enterprise Admin credential go through the keystore's system kinds (`SealForSystem`, `StoreSealedCredential`, `ReadForJob`), never through the documentation form.
- The keystore's import ceiling is 8,192 records; the server then applies each kind's own limit.

## As built (rc.37)

- **Restore in place needs no keystore and no password.** Only the CA's database (and, if chosen, its settings and template list) comes back; the CA's private key stays on the computer. Verifying the key and showing a backup's password need the keystore open; the console says so where it applies, and an operator with a sealed keystore is never stuck in a restore.
- **The download link is `/api/v1/ca-backup-downloads/{token}`.** The first draft, `/ca-backups/download/{token}`, clashed with `/ca-backups/{id}/approvals` in the router and would have stopped the server at start. A handler test now registers every route.
- **Server-raised alerts** (backup failed, backup overdue, a key-bearing backup downloaded or its password shown) are constants in `cabackups`.
- Restore progress shows the status and the reason only, not each step.
- Not built: restore onto a rebuilt server. Not proven on a real CA: the scripts ran on a Windows runner against a standalone root CA only.
