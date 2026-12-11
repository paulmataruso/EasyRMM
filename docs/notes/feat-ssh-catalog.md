# feat/ssh-catalog (S2a): the `linux_ssh` module, server side

Base: `feat/winmod-linux-native` 70cccdda plus `feat/ssh-library` (S2b). Migration prefix `99940`.

## Built
* `server/internal/winmod/linuxssh`: the catalogue (14 native actions, capability `native.linux_ssh.v1`, Linux only),
  result types, guards, the `Service` (`New`, `Actions`, `Wire`), the key-library `Deployer` (`AddAuthorizedKey`),
  key hooks, change settling, `ListBackups`.
* `httpapi/linuxsshapi`: `GET /devices/{id}/ssh-keys` (`{keys}`; `?scope=organization` for the organization's other
  computers, filtered to sites the caller may harden). Needs `device.harden` on the computer (404 otherwise). No private
  material: rows are the public record.
* Migration `99940_ssh_keys.sql`: `ssh_keys` (versioned, RLS by organization and site, rows outlive the device), the
  `linux_ssh` module name in the three module check constraints, the `linux_ssh` job kind.
* Framework (small hunks, WP-M1's area): `winmod.Action.Change` (`ChangeSpec`: opens a `device_changes` row in the job's
  transaction, preview binding by specification hash) and `Action.Prepare` (server-only parameters and secrets, run
  after the step-up); `jobs`: `_credentialKey` injection `{id, org, publicKey}` for `SealsCredential`
  (`SetCredentialKeys`), `KindLinuxSSH`; `modules.LinuxSSH` (non-role, Linux).
* `app.go`: catalogue, `Wire`, `d.SSHKeys.SetDeployer(d.LinuxSSH)`, the route. Coverage floor 85 (87.1% measured).

## Agent contract (matches S1c `feat/ssh-agent-keys`)
Params go to the handler with `action` added by the server. Restore: server adds `fingerprint`, `name` (user key) or
`path` (host key) and the key as secret `secret` (read with `ReadForJob`, purpose `ssh_restore`). Results: `sealed`
rows (`path,keyType,bits,fingerprint,publicKey,credentialId,keyId,enc,ct`), `user`, `skipped`. Sealed bytes are read
from the run output in the result hook, stored with `StoreSealedCredential` (kinds `ssh_host_key`, `ssh_key`), and dropped
from the stored result. A repeated backup of the same key stores nothing new. A new key at a path supersedes the old
row, which keeps its credential. `authkey_add` takes `user`,`key`; `authkey_remove` takes `user`,`keyId`,`confirmLastKey`.

## Tiers
status/users/sessions: view. config_preview: harden, read. config_apply, hostkey_regenerate, hostkey_restore,
authkey_add, userkey_restore: tier 3 (typed confirm, step-up). service_restart, authkey_remove, userkey_generate:
tier 2 (typed confirm). hostkey_backup, userkey_backup: tier 1.

## Proven
Integration (PostgreSQL): versioned rows, rows survive a deleted device, cross-device restore needs harden on both
sites and reads through the keystore, other organization not found, technician refused, step-up and preview required,
open change blocks writes not reads, host settling (armed, refused, probe_failed, kept), list scopes, SQL scan finds no
private key text. Not proven on a real computer (agent S1a/S1b code and the sshd actions are other packages).

## Decided in review
* Gated by the change lock: config_apply, service_restart, hostkey_regenerate, hostkey_restore. authorized_keys and
  user keys are not (a key may be needed to test the sign-in during a change).
* Host-key changes have no separate preview action; their dialog carries the warning.
* `confirmLastKey` is a plain Boolean the console sends after the typed confirm the action already needs.
* `authkey_add` is tier 3 as planned, so a library deploy needs a step-up first (the deploy route itself does none).

## Not done
* `change_keep/revert/status` are control jobs built by `changes.Module`, not catalogue actions; no quick lane (NativeJob
  has none). Agent must read `action` `change_keep|change_revert|change_status` with `opId`.
* S1a's status/users/sessions result shapes may differ from the types here; reconcile when S1a merges (`Typed` is strict).
* S1b (sshd config, host-key regenerate/restore) agent parameters are my guess (`type`, `bits`, `windowSeconds`).
* Migration also adds `linux_ssh` to the module and job-kind constraints that WP-M1 and FW also touch: keep one list.
* `linuxsshapi` has no handler test of its own (service tests cover the rules).
* A failed `StoreSealedCredential` after the result tx may leave a credential without a row if the tx later fails.
