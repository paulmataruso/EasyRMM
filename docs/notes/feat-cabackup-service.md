# feat/cabackup-service (C2, CA backup service)

Base: `origin/feat/winmod-run-files` at dc218fb9 (WP-M2). Migration prefix 99980.

## Built

- Migration `99980_ca_backups.sql`: `ca_backup_policies` (key choice has no default), `ca_backups` (`device_id` SET NULL, so a removed
  computer's backups stay listed), `ca_restores`, `ca_backup_links` (token kept as a hash), `ca_backup_approvals`, and the unique
  index of the four alert kinds. RLS by organization and site; links and approvals system-only.
- `server/internal/cabackups`: policy (schedule in the site's zone, forced key choice, tier 3 with key / tier 2 without), manual and
  scheduled backup (scheduled checks `devscope.Allowed`), result hook (`OnResult`), worker (`Run`: due, ingest, sweep, restores, overdue,
  tidy), file copy with SHA-256 check to `<data>/ca-backups/<org>/<backup>/` (0600/0700), password credential via
  `StoreSealedCredential` (works with the keystore sealed), retention (never the newest verified), verify (structure, key), one-use
  download link bound to the session, show password (keystore reveal), two-person approvals, restore in place with `_knownRevocations`
  from EasyRMM's own audit rows, journal polling, alerts, orphan credential sweep.
- `httpapi/cabackupsapi`: 18 routes (see `api.go`).
- WP-M2 file API used: `RunFiles`, `OpenRunFile`, `DeleteRunFiles`, `StoreJobInput` (through a new `WinmodInput.Inputs` hook, in the job's
  transaction), `DeleteJobInputs` (not called by C2; inputs expire after 6 h and with the job. WP-M1's settle cleanup should call it).
- `jobs/winmod.go` hunk (shared, small): `WinmodInput.Inject` (server-only `_` parameters merged after validation, never from a request body)
  and `WinmodInput.Inputs`. WP-M1/X3 may already have an equivalent: keep one.
- `app.go`: imports, `Deps.CABackups`, construction + `OnWinmodResult`, route registration, `Run`.
- Docs: `docs/operations/certificate-authority-backups.md`, a line in `backup-restore.md`.

## Contract with C1 (scripts), as coded in `types.go`

Actions `certificate_authority.{backup,backup_verify,backup_verify_key,restore,restore_status}`. Backup params
`{caName, includeKey, localCopies}` plus injected `_credentialKey {id, publicKey}` when the key is included; result `BackupResult`
(parts named as the files handed back, `password` sealed `{credentialId, keyId, enc, ct}`). Verify params `{caName, includeKey, thumbprint,
parts[], kind}` with the parts as inputs named `part-<name>`; key verify adds the `password` secret; result `VerifyResult`. Restore params
`{opId, caName, backupTime, caCertHashes, crlNumber, maxCrlGap, parts[], restoreConfig, restoreTemplates, ackOutside, ...}` plus
`_knownRevocations`, confirm `certificate_authority.restore:<computer>`; `restore_status {opId}` returns `RestoreStatus`.
The `_credentialKey` is passed through `Inject`; if X3 adds its own injection for `SealsCredential`, drop ours.

## Decided in review

- Download and show-password approvals are their own table (the export approvals are for exports); same approvers
  (`device.recovery_key.approve`), one use, one hour.
- The alert kinds are server-raised (like Hyper-V's), not monitoring policies, so they are consts in `cabackups`, not in
  `winmod/certauth/alerts.go` (which would only hold dead copies).
- A part is at most 64 MiB (WP-M2's file limit): a larger CA database is refused by the run, not split.
- A backup row that is `failed` keeps its row for the history; a manual start the server refuses leaves no row.

## Proven

PostgreSQL integration tests in `cabackups_integration_test.go` with a fake jobs service and keystore: policy zone and forced choices;
dev-scope; key injection; stored while keystore sealed; failed and bad files; orphan credentials; retention; download link rules; two-person;
removed device; overdue; restore refusals, known revocations (reinstated and older ones left out), journal and rollback alert; verify.

## Not done

- Not proven with the real jobs service, keystore or a CA: C1's scripts do not exist on this branch (no real-machine proof; the proof runner does it).
- Restore onto a rebuilt server (wave 2). No restore preview of the computer's own `collect` lists (the server's preview shows what it knows).
- CRL gap and `different_ca` checks are the computer's; the server only passes the data.
