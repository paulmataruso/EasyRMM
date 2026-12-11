# feat/ssh-web-tab (S3a)

## Built
The device SSH tab: `web/src/pages/devices/ssh/` (Overview, Settings with preview then apply, Authorized keys, Host keys,
Key pairs), `web/src/components/ssh/KeyPicker.tsx`, one line group in `DeviceDetailPage.tsx`, `docs/operations/ssh.md`.
Uses `RevertBanner`, `KeystoreNotice`, `RevealSecretDialog`, `RowMenu`, `Segmented`, `ConfirmDialog`-style typed confirms.

## Proven
vitest (`ssh.test.tsx`, 13 tests): sources, drop-downs, preview to apply (same opId, confirm text), guard refusal blocks
apply, banner, row menu, add and remove key, keystore sealed and not set up, read failure, Windows hides the tab.
tsc and the UI lint pass. Nothing was run against a real computer.

## Decided in review
* Section kept in the URL as `ssh=<section>`.
* Typed confirm is the computer's name for sshd and host keys, the account name for key actions.

## Needs from the server (not in this package)
* `GET /devices/{id}/ssh-keys` returning `{keys: SshBackup[]}` (rows of `ssh_keys`: id, kind, keyType, bits, fingerprint,
  publicKey, path, linuxUser, deviceId, deviceName, credentialId, supersededAt, createdAt); with `?scope=organization`
  the other computers' of the organization. Restore and "show private key" depend on it; without it the backup lists are
  empty and the tab says so.
* `RevertSecretDialog` and `web/src/components/firewall/` were not in the base; the tab uses what exists.

## Not done
Bulk deploy, 24-hour history (W2). Private key show for library keys is S3b.
