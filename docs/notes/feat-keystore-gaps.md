# feat/keystore-gaps: notes for the changelog and for the security review

ADR-0081 amended 2026-12-03. Migration `91201_escrow_recheck.sql` (renumber at integration).

## What changed (for the changelog)

* **Escrow is checked again after a restore.** A restore from the console has the keystore open every verified
  recovery key again. Settings, Keystore, "Recovery keys after a restore" says per computer which keys are fine, which
  must be escrowed again and which cannot be opened (a key version the restore did not bring back). "Ask this device",
  "Ask every device" make the agent send its protector again. "Check every recovery key again" starts a check by hand
  (after a restore at the host, say).
* **The protection of an open keystore can be changed from the console**, with no restore: security chip, passphrase,
  new passphrase, key file. Step-up, platform settings permission, the current passphrase for a passphrase keystore,
  audit (`keystore.change_protection`), the keystore's own log.
* **A browser test of the keystore** (`make e2e-keystore`).

## The code that handles key material (for review)

Nothing new is cryptographic. No primitive, format, salt, AAD or KDF parameter changed.

1. `server/internal/keystored/protection.go`, `ChangeProtection` (the whole function). Holds every KEK version
   (`k.keks[v].Bytes()`) and passes it to `next.Seal(v, kek)`, the same `protector.Seal` that init and restore use
   (`newProtector` in `restore.go`, unchanged). The sealed output is written to files of the next generation, and
   `state.json` is saved once (`saveState`): that is the commit. The old passphrase protector's wrap key is wiped
   (`passProtector.Lock`) after the commit; the new one is wiped if anything fails before it (`lockNew`).
   KEKs are read only through `Secret.Bytes()` under `k.mu`, and not copied.
2. `server/internal/keystored/protector.go`, `passProtector.Matches`: derives the wrap key from the typed current
   passphrase with the existing `derive` and compares it to the held wrap key with `subtle.ConstantTimeCompare`; the
   derived key is zeroed.
3. `server/internal/keystored/keystore.go`: `blobPath` / `blobPathGen` (which file holds a version's sealed key) and
   `dropOrphanBlobs` (removes `kek-v*.sealed*` files the state does not name, at Open). `restore.go` carries
   `BlobGen` over when it restores over a set-up keystore (two lines).
4. `server/internal/keystored/state.go`: `stateFile.BlobGen` (`json:"blobGen,omitempty"`). The state file format number
   is still 1. An older build would ignore the field and look for generation 0 files: **downgrading after a change of
   protection needs a restore from the recovery file.** Not handled; noted in the ADR is not needed since ops docs say
   the recovery file still restores it.
5. `server/internal/keystored/server.go`: the new op is on the console list (refused when console setup is off, never
   on the admin socket) and `req.Current` is zeroed with the other secrets. `keystore/setup.go` clears
   `req.Current`, `req.Passphrase` after the call.
6. Re-check (`server/internal/keystore/recheck.go`): sees no key. `recheckOne` calls the existing `VerifyEscrow`
   (keystore opens the record inside itself, answers match or mismatch). The server stores the verdict. `EscrowAgain`
   only sets `state = 'stale'` on records the re-check found `failed`.

Two judgement calls to look at:

* `recheckOne` treats the keystore's `kek_version_missing` and `bad_request` answers as "unreadable" (the organization's
  key cannot be opened). `bad_request` is also what `VerifyEscrow` answers when the wrapped key does not open for the
  organization, which is the right reading after a restore of the wrong keystore; it would also hide a malformed
  request, which the server never sends.
* A passphrase keystore is changed only with its current passphrase; a TPM or file keystore only with the step-up.
  Whoever holds a signed-in super administrator session and a TOTP can therefore move a TPM keystore to a passphrase
  they choose. That is what the ADR's console setup already allows (set up, unseal, restore), so it was not
  tightened.

## What was proven, and where

* `keystored` unit tests (`protection_test.go`, `protection_tpm_test.go` with the software TPM): passphrase to key
  file to new passphrase to new passphrase, across restarts; a wrong or missing current passphrase refused and counted;
  sealed, unknown mode, same mode, short passphrase refused with nothing written; orphan files removed at Open; the
  recovery file still restores after changes; restore over a changed keystore; TPM to passphrase and back.
* Integration (a real keystore on a real socket, real PostgreSQL): `TestEscrowIsCheckedAgainAfterARestore` (fine,
  again, lost; audit; step-up and permission; the agent's next report asks, its upload verifies and ends fine),
  `TestChangeProtectionFromTheConsole`, and the API test `TestKeystoreSetUpThroughTheAPI` (routes, step-up, no-store,
  audit has no passphrase).
* Web unit tests (`keystore.test.tsx`).
* `make e2e-keystore` in a real Chromium against two real servers and keystores (no TPM): set up with a passphrase,
  download the recovery file, restart (sealed), wrong passphrase refused, unseal, change the passphrase, old one
  refused after a restart, new one opens; restore of the downloaded file on a fresh database and keystore; restart and
  unseal.

## Not done

* Escrow records are not put through the browser test: an agent's HPKE-sealed record is made in the Go tests; the
  browser story stops at the keystore and the re-check card with no records.
* The CI step for `make e2e-keystore` raises the runner's memlock limit with `sudo prlimit` (the keystore refuses to
  start without locked memory). Not run on GitHub; check it on the first CI run.
* A restore at the host does not start the re-check by itself (the server does not see it): the console has the
  button, and the docs say so.
* No host command for changing the protection (the console is the way; at the host, restore still re-seals).
* A device that is offline stays "waiting for the device" until it reports.
