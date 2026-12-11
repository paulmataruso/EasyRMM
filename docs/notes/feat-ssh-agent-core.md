# feat/ssh-agent-core (S1a, agent SSH core)

Base: `feat/winmod-linux-native` at 70cccdda (WP-M1 first commit).

## Built
- `agent/sshmgr` (Linux): registry filled by `init()` (`Register`), strict `Decode`, native result lines.
  Actions: `status`, `users` (paged by `fromUid`), `sessions`, `authkey_add`, `authkey_remove`.
- `sshd.go`: `sshd -T` (with `-C user=` for Match), where each setting comes from (Include followed), Match blocks,
  hardening keys, socket activation (`ssh.socket`), crypto policy, host key public halves, the open change (read of
  `/var/lib/easyrmm-change`, no lock). `/run/sshd` is made before `sshd -T`.
- `fsafe.go`: descriptor-based access. Every component `O_PATH|O_NOFOLLOW|O_DIRECTORY`; owners and modes read from the
  descriptor; `st_nlink > 1` refused; replace by temp (`O_EXCL|O_NOFOLLOW`), fchown, fchmod 0600, fsync, rename;
  `changed_meanwhile` if the file differs from the read.
- `authkeys.go`: option whitelist (`from=`, `expiry-time=`, `restrict`, `no-*`); private-key text refused; weak keys
  refused; unparsable lines come back as their hash only; `last_admin_key`; `keys_file_unsupported`.
- `main.go`: capability `native.linux_ssh.v1` and the `linux.ssh` handler, Linux only.

## Proven
- Unit tests (`go test ./agent/sshmgr`, as root and as UID 1234): symlinks at home, `.ssh` and file; foreign owner;
  group/world write; hard link; race (`changed_meanwhile`); option refusals; last_admin_key; Ubuntu socket fixture.
- Live on 172.16.0.78 (Ubuntu 24.04, socket activation): status, users, sessions read; added a throw-away key for
  `rmmtest`, signed in with it, `command=` refused, removed it, file byte-identical afterwards. Binary removed.

## Decided in review
- A symlink in the system part of the home path (`/home -> /var/home`) is followed once up front; the target is
  checked like any folder. Below home no symlink is allowed.
- `last_admin_key` passes when password sign-in is on and the account's password is not locked.
- DSA and RSA under 2048 bits are refused on add.

## Not done / for later slices
- No sshd change exists in S1a, so no `linuxrevert` call yet; S1b adds `config_apply` behind `rv_arm`.
- `service_restart`, host keys (S1b), user key pairs and sealing (S1c).
- Not run on Rocky/SELinux images; `restorecon` after a write is untested live. Coverage of the package is 72%.
