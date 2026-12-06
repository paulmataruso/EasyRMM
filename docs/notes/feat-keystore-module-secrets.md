# WP-K: keystore, module secrets (feat/keystore-module-secrets)

Package 6 of the firewall, SSH and AD CS plan (`OWNER1205_PLAN.md` section 6, defect 5).

## What changed (for the changelog)

* **Fixed:** a sealed keystore no longer blocks sealing new secrets. `ensureCredentialKey` needed the keystore
  "ready" even to load an existing key; sealing needs only the organization's public key. Now `OrgCredentialKey`
  loads an existing key from the database in any keystore state and makes the first key only while ready. A person's
  credential create/update, and the system's own stores, work while the keystore is sealed. Opening a secret still
  needs it open.
* **New credential kinds** `ssh_key`, `ssh_host_key`, `ca_backup` (migration `98800_credential_kinds_keys.sql`:
  kind check, ciphertext up to 8,208 bytes). A key or backup password holds up to 8,192 bytes (`MaxKeySecretBytes`);
  typed kinds stay at 1,000. `escrowcrypto` `maxRaw` is 8,192. The keystore's import limit follows it; the server
  holds an imported secret to its kind's size (from the sealed size).
* **Reveal permission per kind:** `device.harden` for `ssh_key` and `ssh_host_key`, `ca.manage` for `ca_backup`,
  `doc.credential_reveal` for the rest. `CanReveal` in the record follows it.
* **New service API** (`server/internal/keystore`):
  * `seal.go`: `OrgCredentialKey`; `SealForSystem` (system caller only, behind `devscope.Allowed`);
    `StoreSealedCredential` (refuses a key that is not the organization's active one with `key_rotated`, in one
    transaction holding the key row; a person needs the kind's reveal right);
  * `jobread.go`: `ReadForJob` (system only, the job names the kinds it may open, `ErrWrongKind`, audited
    `credential.reveal` with the purpose); `ReadForReader` (BMC) now calls it, behaviour unchanged;
  * `readiness.go`: `ReadinessOf` and `GET /api/v1/organizations/{id}/keystore-readiness`
    (`state`, `orgCredentialKey`, `canSeal`, `canOpen`).
* The documentation panel does not make or change the new kinds ("Keys are added in the SSH key library and the CA
  backups"); the credentials list leaves out `ssh_host_key` unless `?hostKeys=1` (a checkbox in the panel).
* **Console:** `components/keystore/KeystoreNotice.tsx`, `useKeystoreReadiness.ts`, `RevealSecretDialog.tsx`
  (moved out of `CredentialsPanel.tsx`, which uses it). Docs: `docs/operations/keystore.md` ("When the keystore is
  sealed") and `credentials.md` ("Keys the system makes").

## Proven where

* Integration tests against PostgreSQL 18 with a real keystore process on a real socket
  (`seal_integration_test.go`): seal and store while sealed with an existing key; no key while sealed is refused
  with `keystore_needs_open` and leaves nothing stored; stale/another organization's key refused; 8 KiB round trip
  through `ReadForJob`; audit and reconciliation balance (`Reconcile` finds no mismatch); reveal permission per kind
  and role; typed kinds refused; host keys hidden; dev-scope; an export of 41 records (40 of 8 KiB) through the
  socket within `MaxMessage`, imported into another organization and opened.
* Unit: `escrowcrypto` 8 KiB seal/open and the 8,193-byte refusal; web tests for the notice texts and links.
* **Not proven on a real machine.** Nothing here touches a host. The owner's keystore (sealed after upgrades) is
  proof item S-9, conditional on a restart window.

## Decided in review

* `recovery_pending` is a sixth readiness state (the plan lists five): unsealed but the recovery check not finished
  is not "ready", and telling the person to type a passphrase would be wrong. The notice says to finish the check.
* Per-kind reveal permission applies at the credential's own level (organization or site).
* The documentation form cannot create or change to the system kinds; the system's stores use
  `StoreSealedCredential`.
* "Keystored export limit kind-aware" is done as: the keystore's import ceiling is 8,192; the server then applies
  the kind's own limit. The export's per-record count limits are unchanged.

## Not done

* No callers yet: SSH, CA backup and Enterprise Admin code (later packages) call `SealForSystem`,
  `StoreSealedCredential`, `ReadForJob`. The notice component is not placed on any page yet (the SSH tab, SSH keys
  and CA Backups pages do not exist in this branch).
* A readiness route test in `keystoreapi` and a web test of the host-keys checkbox were not added.
