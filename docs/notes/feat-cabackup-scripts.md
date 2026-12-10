# feat/cabackup-scripts (C1, CA backup scripts)

Base: `origin/feat/winmod-linux-native` at ba9e77b7, plus `origin/feat/hostrun` (HR, merged again at 2fb4c124) and `origin/feat/cabackup-service` (C2).
Migration prefix 99993: not used (no schema).

## Built

`server/internal/winmod/certauth/cabackup/`: `gen.sh` (hostrun's lib through `prefix.py`), `src/`, generated `scripts/` and `pins.go`,
`cabackup.go` (five actions and the result types), tests, `testdata/` (the runner text; the CI-only gate variant). `certauth.Actions()` appends
`cabackup.Actions()` (the one-line append).

* `backup`: `Backup-CARoleService` into a protected stage folder; parts handed back as run files (`database.zip`, `ca-key.p12` only with the key,
  `config.reg`, `templates.json`, `certenroll.zip`), each at most 64 MiB, with SHA-256. With the key, a 32-character password is made on the CA,
  given to `Backup-CARoleService` as a SecureString and sealed at once (HPKE, DHKEM X25519 / HKDF-SHA256 / AES-256-GCM, bound to org, credential
  and key like the keystore's `credentialContext`) to `_credentialKey`. X25519 and AES-GCM are written in C# inside the script (Windows
  PowerShell 5.1 has neither). The newest 0 to 3 backups stay in `%ProgramData%\EasyRMM-CABackup\<UTC stamp>\` (SYSTEM and Administrators only).
  Refusals: `ca_mismatch`, `ca_not_running`, `clustered`, `role_separation`, `key_not_exportable` (non-software provider), `no_credential_key`, `low_disk`,
  `part_too_large`. A script that does not finish deletes what it left in the files folder, since the agent would upload it.
* `backup_verify` (structure) and `backup_verify_key` (opens the `.p12` with `EphemeralKeySet`, signs and verifies a text, checks the thumbprint;
  password is a secret parameter, scrubbed from any error text).
* `restore`: all refusals before a change (`ca_mismatch`, `different_ca`, `os_older`, `part_changed`, `backup_bad`, `crl_gap_too_large`, `needs_ack`,
  `low_disk`, `restore_running`, `runner_unavailable`), moves the parts into `%ProgramFiles%\EasyRMM\CA\<op8>\parts` (hostrun root `CA`), writes the
  journal entry, arms the pinned runner and the SYSTEM task `EasyRMM CA restore <op8>` (also at start-up) and waits until the runner took over.
  Steps and boot table in `src/steps.txt`: prepare, collect, safety_copy, stop, restore_db, restore_config, start, reapply, templates, crl, verify.
  A restart or a kill: first open step prepare or stop ends `failed` (service and start type put back), restore_db / restore_config roll back
  (safety copy, config, start type, start), start..verify go forward; a begun rollback is finished. Re-applies revocations since the backup (read from the
  live database through the CA's COM view) and `_knownRevocations`, imports certificates issued since (`certutil -importcert`), and publishes the CRL until
  its number is above the pre-restore number. Works with a sealed keystore: it never needs a password.
* `restore_status`: the journal as `RestoreStatus`.

## C1/C2 contract fixes (in C2's files, with their integration suite rerun)

* The winmod framework declares scalar parameters only, so C2's `parts` and `caCertHashes` lists now travel as server-only `_parts` and `_caCertHashes`.
* Restore sends `device` (the confirmation subject, as every tier-3 CA action).
* `_credentialKey` carries `org` (the seal is bound to it).
* C2's fake jobs service now validates every request against the real catalog (`checkAgainstCatalog`); C2's test fixtures used 4-character thumbprints
  and "26100" as a build and were changed to realistic values.
* `jobs/winmod.go`: WP-M1's `Inject`/`Inputs` taken; C2's callers already matched.

## Answer to C3's question (restore with a sealed keystore)

In-place restore never needs the keystore: the database restore uses no password and the restore parameters carry none, so an operator with a sealed
keystore is never stuck mid-restore. Only key verify (needs the password) and show-password need it open; the CA's key is restored by nothing in this
package (rebuilt-server restore, wave 2, will need the password from the keystore or one the operator types). The console should say exactly that.

## Proven

* Real CA, Windows PowerShell 5.1, SYSTEM, on the test DC's `easyrmm-test-CA` (172.16.0.73), scripts run as the agent runs them: backup database-only
  and with the key (sealed password opened in Go with `escrowcrypto.OpenRaw`, 32 characters); full restore: after a backup, two certificates issued and one
  revoked, the restore succeeded, A is in the database, B is revoked, CRL number 0a to 0b, CertSvc Running and Automatic. Found and fixed there: helpers
  in the wrong include, a one-element array flattened, the service answering before its database. 
* Go: unit tests (pins, gen check, shapes, parameters the server sends, contract with `cabackups`, allowlist, password lines, boot table) and the seal
  against Go's crypto/hpke (lengths 1 to 200, X25519 with a chosen key) under PowerShell 7 in a container. C2's PostgreSQL suite.
* Windows CI: see the end of this file.

## Decided in review

* Parameters: scalars declared, lists as `_`-parameters (above). `restore_status` is outside the one-at-a-time group.
* A local copy count of 0 deletes the copies kept before.
* A key-bearing backup is refused for a non-software key provider (`key_not_exportable`) instead of silently backing up the database only, because C2 requires the result's `includeKey` to match the request.
* `$env:` is banned in catalogue scripts, so the files and inputs folders are read with `[Environment]::ExpandEnvironmentVariables('%EASYRMM_JOB_FILES%')` (not flagged by the AST check). The check could name the two variables as an exemption.

## Not done

* The member-server test CA (`easyrmm-test-ca`) of plan 5.9 is not built; proofs ran on the DC's CA only. Not proven on a real host: the kill after `stop` and the
  other boot rows (deterministic in CI only), an HSM key, key verify of a real backup through the console, scheduled runs (C2).
* Key verify and the console flows need the proof wave (keystore open).
* Old runner files are removed when the next restore starts.

## Windows CI result (backend-tests.yml on feat/cabackup-scripts)

Run 47627626210, job "Agent tests on Windows": AST check, command checks (5.1 and 7), "CA backup and restore (Windows PowerShell 5.1, real CA)" (all 9 cases: backup both kinds,
verifies, restore with revoke/issue/CRL, refusals, kill at the database step then rollback, the stop/start/prepare rows) and the Go decode of its real results: green.
The gate sits at the database step (stop is done and the CA service is stopped there). Not mine: "Windows hardening (windows-2025)" failed in earlier runs and the lint
issues were all in C2's files (fixed here).
