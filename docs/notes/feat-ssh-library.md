# feat/ssh-library (S2b): the organization's SSH key library

Base: `origin/int/owner1205` at 0cb8a61c (has WP-K). Migration prefix `99700`.

## What was built

* `server/internal/sshkeys`: the library service, no job.
  * Generate (Ed25519 default; ECDSA 256/384/521; RSA 3072/4096), import (a private key, sealed at once; or a public key
    alone), list, rename, delete, show or download the private key, deploy the public line to one computer.
  * Private keys are made in memory as OpenSSH text, sealed with `SealForSystem`, stored with `StoreSealedCredential`
    (kind `ssh_key`, credential name is the fingerprint, never the key name), and wiped. Saving works while the keystore
    is sealed once the organization has its key; without a key it says the keystore must be open once.
  * Import refuses: garbage, a passphrase-protected key, DSA and other types, RSA under 2048 bits, options or
    certificates on a public line, both or neither of private/public, and text over 8,192 characters. Errors never repeat
    the key text. Every private key is stored in one form (OpenSSH).
  * Show and download: `device.harden` at the organization, the key's name typed back, a reason, then the keystore's own
    `RevealCredential` (step-up, rate limits, `credential.reveal` audit). A second audit record
    (`ssh_key.show` or `ssh_key.download`) says which. No record, no key.
  * Delete: `device.harden`, step-up, typed name; removes the sealed credential in the same transaction.
  * Audit actions: `ssh_key.generate|import|rename|delete|show|download|deploy`; details hold IDs, type, bits and
    fingerprint only.
* `server/internal/httpapi/sshkeysapi`: `GET|POST /organizations/{id}/ssh-keys`, `POST .../ssh-keys/import`,
  `PATCH /ssh-keys/{id}`, `POST /ssh-keys/{id}/delete|reveal|download|deploy`. A shown key is written by hand into a
  zeroed buffer, `no-store`, never through the JSON encoder. Readiness is the existing
  `GET /organizations/{id}/keystore-readiness`.
* Migration `99700_ssh_key_library.sql`: table `ssh_library_keys` (public record, RLS by organization).
* `app.go`: import lines, `Deps.SSHKeys`, its construction beside the keystore's step-up, one `Register` line.
* `scripts/ci/check-coverage.sh`: floors `sshkeys` 85, `sshkeysapi` 80.

## Proven where

* Unit: key generation of every type, import refusals and forms (PEM, PKCS#8, OpenSSH), API routes, escaping, no
  route without a session.
* Integration, real PostgreSQL and a real keystore process (passphrase mode): every type generated; technician refused;
  reveal needs typed name, reason, step-up; audit rows; keystore restarted so it is sealed, generation still works and
  reveal is refused; deploy sends the public line only, other organization's computer is not found; delete removes the
  sealed key; a scan of `ssh_library_keys`, `credentials`, `audit_log`, `jobs` as the database owner finds no private
  key text (`PRIVATE KEY`, `OPENSSH`, the base64 header). Coverage 86.9% (sshkeys), 85.7% (sshkeysapi).
* Not proven on a real computer: deploy (the module is S2a).

## Decided in review

* **Own table, not `ssh_keys`.** The plan's `ssh_keys` table belongs to S2a (host and user keys, versions). The library
  needs only a public record per key, so it has `ssh_library_keys`. The integrator may merge them; the credential link
  is the same.
* Managing the library, including listing, needs `device.harden` at the organization (as §4.4). A site-level
  administrator cannot list it; S3a's key picker therefore works for organization-level roles only. Revisit if the
  owner wants site administrators to pick.
* Credential name is `SSH key <fingerprint>`, so renaming a library key never leaves a stale name in the Credentials list.
* Import accepts RSA from 2048 bits (generation makes 3072 or 4096).
* Delete is a POST (`/delete`) so it can carry the typed name.

## Not done, and why

* **Deploy needs a `Deployer`.** `sshkeys.Service.SetDeployer` takes an object with
  `AddAuthorizedKey(ctx, caller, deviceID, user, line) (job, error)`. The `linux_ssh` module (S2a) must provide it and
  the integrator must call `d.SSHKeys.SetDeployer(...)` in `app.go`. Until then deploy answers `ssh_not_available`.
* No web page (S3b). The console should show `KeystoreNotice` from the readiness route.
* No ADR edits (WP0 owns ADR-0102); this note is the correction input: the library table is `ssh_library_keys`.
