# feat/ssh-agent-keys (S1c, agent keys)

Base: `feat/ssh-agent-core` (S1a, merged through its notes commit) plus `feat/keystore-module-secrets` (already in S1a's base).

## Built (`agent/sshmgr`, Linux)
- `seal.go`: `NewSealer` reads the server-injected `_credentialKey` (`{id, org, publicKey}`; public key is 32 bytes, base64),
  seals with `escrowcrypto.SealRaw` under the same context as the server's `credentialContext`
  (org, "credential", credential ID, "secret", key ID). The agent picks the credential ID. Result row:
  `{path, keyType, bits, fingerprint, publicKey, credentialId, keyId, enc, ct}` (base64). `Secret` type: prints as
  "(secret)" in every form, marshals as "(secret)", can be wiped.
- `keys.go`, actions:
  - `userkey_generate` (ed25519 default, ecdsa 256/384/521, rsa 3072/4096): key made in Go, **sealed first**, then written as
    the user's files (private 0600, public 0644, `.ssh` 0700, owner and group of the user, created with `O_EXCL|O_NOFOLLOW`
    through the safe descriptors, `restorecon` on SELinux). `backup` defaults to true; without a sealing key the action
    refuses (`keystore_required`) and writes nothing. `key_exists` if the pair is there.
  - `userkey_backup`: seals an existing private key (a passphrase-protected one is refused).
  - `userkey_restore`: needs `fingerprint` and `secret`; mismatch writes nothing (`fingerprint_mismatch`); refuses to
    overwrite (`key_exists`); writes the `.pub` too if missing.
  - `hostkey_backup`: seals each `HostKey` file of `sshd -T` that is `/etc/ssh/ssh_host_*_key`, root-owned, not open to
    others; others are listed under `skipped` with a code.
- `authkeys.go` (S1a's file, one hunk): `confirmLastKey` on `authkey_remove`. The agent still refuses `last_admin_key`
  unless the server sends it after the operator typed the confirmation.

## Proven
- Unit tests (`go test ./agent/sshmgr`, as root and as UID 1234, 75% coverage): every key type, file modes and owners,
  restorecon called, sealed copy opens only with the right key, org and key ID (not another org, key ID or private key),
  no `PRIVATE KEY` in any result, refusals (no sealing key, key_exists, bad type/bits, symlinked `.ssh`, passphrase,
  unsafe mode, fingerprint mismatch, junk secret not echoed), host key backup, confirmLastKey, `Secret` never prints.
- Live on 172.16.0.78 (Ubuntu 24.04) with a throw-away user `ezk1` (removed afterwards, tool and staging removed):
  generate, add its public key, **sign in with the new key**, backup, delete the pair, restore from the opened backup,
  sign in again; wrong fingerprint refused; host key backup sealed 3 keys. No private text in any output.

## Decided in review
- `_credentialKey` carries `org` too (the context needs it); the server slice must inject it.
- A restore never overwrites an existing private key; the operator removes it first.
- Generated keys have no passphrase.

## Not done
- SELinux labels were proven only with a fake runner (.78 and .79 are Ubuntu, no RHEL-family image used).
- Server side (`SealsCredential` injection, `StoreSealedCredential` hooks, tiers, typed confirm) is S2a's.
- `agent/sshmgr` coverage is 75%, below the plan's 80 floor (S1a was 72%); no floor line was added by this slice.
