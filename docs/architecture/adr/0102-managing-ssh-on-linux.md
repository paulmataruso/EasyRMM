# ADR-0102: Managing SSH on Linux computers

* Status: Accepted (2026-12-10). Built in 1.0.0-rc.37: the agent's SSH manager (`agent/sshmgr`), the server module (`winmod/linuxssh`), the organization's key library (`sshkeys`), the device SSH tab and the organization's SSH keys tab.
* Asked for by the owner (2026-12-05). Everything else is decided in review.
* Builds on: ADR-0073, ADR-0081, ADR-0051, ADR-0076, ADR-0066, ADR-0101 (`linuxrevert`, device changes).
* Amends: ADR-0073 (non-role modules may be Linux; native actions on Linux behind a capability; `SealsCredential` via
  the server-only `_credentialKey` parameter); ADR-0081 (kinds `ssh_key` and `ssh_host_key`, revealed only with
  `device.harden`; secrets up to 8 KiB; agent-sealed credentials; sealing needs only an existing public key).

## Decisions

* `linux_ssh` is a non-role Linux module. Every action is native (`agent/sshmgr`), capability `native.linux_ssh.v1`.
* EasyRMM's drop-in is `/etc/ssh/sshd_config.d/10-easyrmm-ssh.conf`. Hardening's `00-` keys are read-only. On RHEL 8 an
  `Include` line is added, as hardening does.
* Private keys are sealed on the host to the org's credential key and stored as credentials. A key reaches a host only
  for a restore (`ReadForJob`, audited `credential.reveal`, `Secret` parameter), after a fingerprint check.
* Every write takes the change lock and runs behind keep-or-revert (ADR-0101, Safety).

## Scope

| Item | When | Why |
|---|---|---|
| sshd status and effective settings with sources, Match blocks, crypto policy, socket activation | **Release C** | needed for every change |
| sshd settings (drop-downs), preview with a real `sshd -t`, apply behind keep-or-revert | **Release C** | asked |
| Restart sshd or `ssh.socket` | **Release C** | stop and disable refused |
| authorized_keys per user: list, add, remove | **Release C** | asked |
| Host keys: list, back up, regenerate and restore **behind keep-or-revert** | **Release C** | asked |
| User key pairs: list, generate, back up, restore | **Release C** | asked |
| Org SSH key library: generate, import, list, delete, show private key, deploy to one computer | **Release C** | "saving keys in a keystore" |
| Bulk deploy and remove; `userkey_delete`; 24-hour sign-in history; "where it is" | **W2** | not asked in the first release |

### The keystore on a real install, and what the console shows

* With passphrase protection (the owner's host, no TPM) the keystore is **sealed after every restart or upgrade** until
  someone with `settings.manage` types the passphrase (Settings → Keystore). `ready` means unsealed **and** the
  recovery check finished (`service.go` l.210–218).

| Need | Keystore must be |
|---|---|
| Make the org's credential key (first use) | ready |
| Seal (backup, generate, import) | set up, org key exists (sealed is fine) |
| Read (restore, show, CA backup password, verify's p12 check) | ready |

* `GET /api/v1/organizations/{id}/keystore-readiness` → `{state: ready|sealed|not_set_up|unreachable|setup_at_host,
  orgCredentialKey, canSeal, canOpen}`.
* `KeystoreNotice` (SSH tab, SSH keys, CA Backups) texts:
  * **Not set up:** "Keys cannot be backed up yet: the keystore is not set up." Shows a link for `settings.manage`.
    authorized_keys and sshd settings still work.
  * **Sealed, org key exists:** "New backups still work; restoring or showing a key needs it open."
  * **Sealed, no org key:** "The keystore must be open once to make this organization's key."
  * **Unreachable:** "The keystore cannot be reached."
  * **Set up at the host only:** as not set up, linking the host guide.

### Actions and tiers

Reads need `device.view`; changes need `device.harden`. Every write takes the change lock (§2.1.3).

| Action | Tier | Does | Guards |
|---|---|---|---|
| `status` (5 min) | 0 | version, unit, socket activation, ports, effective settings with source file, Match blocks, hardening keys, crypto policy, host keys, open change | `/run/sshd` first |
| `users` (5 min, `fromUid` paging) | 0 | login accounts, admin, locked, expired, sshd-allowed, keys (type, bits, fingerprint, comment, options, line id), key pairs | |
| `sessions` | 0 | SSH sessions now (`ss`, every port) | |
| `config_preview` | 0 | a private copy of the config tree. Relative `Include` paths are rewritten into the copy; absolute ones (RHEL's crypto-policy back end) stay readable. Runs `sshd -t -f` and `sshd -T -f`; diff, effective before and after, guard answers | writes nothing under `/etc` |
| `config_apply` | 3 | change lock; arm; write drop-in; `semanage port -a -t ssh_port_t` when SELinux is enforcing and the port is new (installing `policycoreutils-python-utils` if missing, shown in the preview); `restorecon` on written files; `sshd -t`; reload, or `daemon-reload` + restart `ssh.socket` on socket activation; banner probe on every port | §4.5 |
| `change_keep` / `change_revert` | 1 / 2 | §2 | quick lane |
| `service_restart` | 2 | restart `ssh`/`sshd` or `ssh.socket` | refused if `sshd -t` fails |
| `authkey_add` | 3 | one line for a user (pasted or library) | §4.6 |
| `authkey_remove` | 2 | one line by id | `last_admin_key` |
| `hostkey_backup` | 1 | seals each host private key | `SealsCredential` |
| `hostkey_regenerate` | 3 | backs up the old key first (refused without a keystore that can seal); new key in Go; **behind keep-or-revert** with `restorecon`, `sshd -t`, reload, banner probe; **the new key is sealed in the same result** | clients will warn; the dialog says so |
| `hostkey_restore` | 3 | from this computer's backups or another computer's in the organization (a rebuilt server); fingerprint check; behind keep-or-revert | cross-device: `device.harden` on **both** sites, counted as a reveal |
| `userkey_generate` | 2 | key pair in Go for a user, as the user's files, `restorecon`; backup on by default | `key_exists` |
| `userkey_backup`, `userkey_restore` | 1, 3 | seal; write back after fingerprint check | restore cross-device as above |

**Library** (`server/internal/sshkeys`, no job): generate (Ed25519 default; ECDSA; RSA 3072/4096) and seal at once;
import (private sealed, or public only); list; rename; delete (tier 3); **show or download the private key** (tier 3: the
credential reveal path, `device.harden` at the org + step-up + reason + rate limits; download is a `.pem`/OpenSSH file
from the same call); deploy to one computer (`authkey_add` there). Managing the library needs `device.harden` at the
organization.

### sshd settings and their guards

Controls are the same as revision 1: Port, ListenAddress, AddressFamily, PermitRootLogin, Pubkey/Password/
KbdInteractive authentication, AuthenticationMethods, MaxAuthTries 3–10, LoginGraceTime 10–600, MaxSessions,
MaxStartups, ClientAlive*, X11/agent/TCP forwarding, PermitTunnel, GatewayPorts, Allow/Deny Users/Groups, UseDNS,
PrintMotd, LogLevel. Ciphers, KEX, MACs, HostKey lines, Subsystem and PermitEmptyPasswords are read-only.

**Refusals:**
* `no_way_in`: after the change no administrator could sign in. It is evaluated with
  `sshd -T -C user=<u>,addr=<a>,host=<h>` for each administrator and each open-session address, so Match blocks count
 .
* `would_cut_session`.
* `port_not_allowed`: an active firewall does not allow the new port. It links to the firewall form, prefilled.
* `address_not_here`, `managed_by_hardening`.
* `overridden`: read from the effective `sshd -T` after the change. `Port`, `ListenAddress` and `HostKey` accumulate
  across files, so a drop-in cannot remove a `Port 22` in the main file; the preview says which file sets it.
* `sshd_invalid`.
* `selinux_port` only when `semanage` cannot be installed.

### authorized_keys, written safely

* Written by Go as root through descriptors. Each component is opened `O_PATH|O_NOFOLLOW|O_DIRECTORY`. Home and `.ssh`
  must belong to the user or root and not be group- or world-writable; otherwise `unsafe_permissions`. The file is
  written as a temp (`O_EXCL|O_NOFOLLOW`), then `fchown`, `fchmod 0600`, `fsync`, `renameat`, and `restorecon` on
  SELinux.
* A file with `st_nlink > 1` is refused. A symlink anywhere is refused. If the file
  changed meanwhile: `changed_meanwhile`.
* A line that does not parse is returned **only as its hash**, never its text.
* Only these options are allowed: `from=`, `expiry-time=`, `restrict`, `no-*`. `command=`, `environment=`,
  `permitopen=`, `permitlisten=` and `tunnel=` are refused. Other `AuthorizedKeysFile` locations are listed, but writes
  refuse `keys_file_unsupported`.

### Data shapes

* **`ssh_keys`**:
  * columns: `id`, `organization_id`, `site_id`, `device_id` (`ON DELETE SET NULL`), `device_name`, `kind` (`library`,
    `host`, `user`), `credential_id` (`ON DELETE SET NULL`), `name`, `key_type`, `bits`, `fingerprint_sha256`,
    `public_key`, `comment`, `linux_user`, `path`, `origin`, `superseded_at`, `created_by`, `created_at`;
  * unique `(device_id, path, fingerprint_sha256)` (versioned: a regenerated key adds a row and marks the old one
    `superseded_at`), and `(organization_id, fingerprint_sha256) WHERE kind='library'`;
  * **RLS by organization and site**, so rows outlive the device.
* **Credentials:**
  * kinds `ssh_key`, `ssh_host_key` (and `ca_backup`, §5);
  * `credential_secrets.ciphertext` check ≤ 8,208; `MaxSecretBytes` per kind; `escrowcrypto` `maxRaw` 8,192;
    keystored export limit kind-aware;
  * reveal permission per kind: `device.harden` for SSH kinds, `ca.manage` for `ca_backup`;
  * host keys are hidden in the Credentials list by default.
* **Sealed result:** `[{path, keyType, fingerprint, publicKey, credentialId, keyId, enc, ct}]`.
  `StoreSealedCredential` refuses a key that is not the org's **active** credential key; the
  job then runs again with the new key.
* **`_credentialKey`** `{id, publicKey}` is injected by the server (X3's mechanism) for `SealsCredential` actions, inside
  the signed parameters.

### Console

* **SSH tab** (Linux devices with the agent): Overview, Settings, Authorized keys, Host keys, Key pairs (`Segmented`).
  It has one `RowMenu`, `KeystoreNotice`, and `RevertBanner` for settings and host keys.
* **Organization → SSH keys:** the library. Show and download use `RevealSecretDialog` (extracted from
  `web/src/pages/docs/CredentialsPanel.tsx` l.279).

### Refused and why

§4.5 and §4.6, plus: stop or disable sshd; `PermitEmptyPasswords yes`; ciphers and host-key lines; a key whose public half
does not match; restore across organizations; changes without systemd or in containers.

---

## Stage 0 corrections (decided in review, 2026-12-06)

- Scripts that change sshd run through `linuxrevert.Script` (or set `RV_LIB`), so keep-or-revert is armed on the host first.
- The keystore has a sixth readiness state, `recovery_pending` (unsealed, recovery check not finished). The notice tells the person to finish the check.
- The reveal permission for a kind applies at the credential's own level (organization or site). The documentation form cannot create or change to the system kinds; the system stores SSH keys through `StoreSealedCredential`.
- **Shipped with 1.0.0-rc.24** (decided in review): `KeystoreNotice` is placed first on the credentials panel, where a sealed keystore
  already stops "Show" today; its words say "secrets", not only "keys". The SSH tab and the SSH keys page add it when they ship.

## As built (rc.37)

- **Revert window:** 300 to 1800 seconds (default 600). The agent, the server's parameter and the console agree; 60 seconds is too short to test a new sign-in.
- **A host key is put back with the key as a job input.** `hostkey_restore` gets the private key the way `userkey_restore` does: the server reads it from the keystore for that one job and delivers it sealed to the agent (the parameter `secret`). It is never a stored job parameter. A test checks the prepared parameters and the stored rows for key text.
- **One sealing helper** in the agent (`agent/sshmgr/seal.go`) serves the host keys, the account key pairs and the backups.
- **Lock-out guards use the computer's real sshd ports** (read with `sshd -T`), never 22. The firewall wizard resolves the SSH service from the ports the computer reports and answers `ports_unknown` when it has none.
- **Adding a key to a computer from the library needs the second factor,** as showing, downloading and deleting a library key do. The console's deploy dialog follows the job to its end and says how it ended.
- **One shared secret dialog** (`RevealSecretDialog`) reads a credential, an SSH host or account key backup, and a library key; the route and the typed name are properties.
- Not proven on a real computer: a reboot inside the window, host-key regeneration end to end, port 2222 end to end, the socket override, and RHEL or Rocky with SELinux enforcing.

## The wire between agent, server and console (rc.39 proof, 2026-12-12)

- **One shape per action, the server's:** the catalog's flat parameters (`actions.go`, named as the console names them) go in, and the result types of `winmod/linuxssh/types.go` come back. The agent keeps its working types and converts at the edge (`agent/sshmgr/wire.go`: `fromWire` before an action, `toWire` after it). Settings arrive as `loginGraceTime: 90`, not as `settings: {LoginGraceTime: [...]}`; the digest is no parameter (the server's change gate already ties an apply to its preview) and is checked only when given.
- A key's type is `ed25519`, `ecdsa` or `rsa` everywhere (the agent said `ssh-ed25519`, so every sealed backup failed the result hook).
- `hostkey_regenerate` takes the key's `path` and makes the same kind of key there; it has no `type` or `bits`. `userkey_backup` takes the pair's file `name`. The agent answers `change_status`, which the server's status reads always asked for.
- **`testdata/sshcontract`** is the contract: the agent's real answers (captured on a Linux computer) and `console_requests.json`. The server decodes every answer with its strict types and the hook's checks, and validates every request against the catalog; the agent's answers may not carry a field the real ones lack; the console's request builders (`sshApi.ts`, `requests`) must give the file's requests.
