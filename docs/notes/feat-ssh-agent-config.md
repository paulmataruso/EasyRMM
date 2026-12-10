# feat/ssh-agent-config (S1b, agent sshd settings and host keys)

Base: `feat/ssh-agent-core` (S1a) at e544218d, merged to b6f9e159. LR (`internal/linuxrevert`) is in that base.

## Built (`agent/sshmgr`, Linux)
- `config.go`: actions `config_preview`, `config_apply`, `change_keep`, `change_revert`, `service_restart`.
  - Settings are a catalog (drop-downs): Port, ListenAddress, AddressFamily, PermitRootLogin, the three
    authentication switches, AuthenticationMethods, MaxAuthTries 3-10, LoginGraceTime 10-600, MaxSessions, MaxStartups,
    ClientAlive*, forwarding switches, PermitTunnel, GatewayPorts, Allow/Deny Users/Groups, UseDNS, PrintMotd, LogLevel.
    Ciphers, KEX, MACs, HostKey, Subsystem, PermitEmptyPasswords are `read_only_setting`. The request is a change
    merged into `/etc/ssh/sshd_config.d/10-easyrmm-ssh.conf`; an empty list removes a key; removing the last key removes
    the file.
  - Preview: a private copy of the tree (Includes into /etc/ssh rewritten into the copy; others, such as the crypto
    policy, stay), real `sshd -t -f` and `sshd -T -f`; diff, effective before and after with the source, guards,
    `specSha`. It writes nothing under /etc and nothing under the change folder (tested by hashing the tree).
  - Guards: `managed_by_hardening`, `sshd_invalid`, `overridden` (read from `sshd -T` of the result; `Port`,
    `ListenAddress` accumulate), `address_not_here`, `port_not_allowed` (firewalld, ufw, nftables, iptables, read only),
    `selinux_port` / `selinux_install`, `no_way_in` and `would_cut_session` (both from `sshd -T -C user=,addr=` for each
    administrator and each open-session address, so Match blocks count; AuthenticationMethods and root rules included),
    `container`, `revert_pending`.
  - Apply: preview again, check `specSha` (`preview_required`), then `rv_arm` through `linuxrevert.Script` (kind `sshd`,
    module `linux_ssh`) **before** any file is written; label port (recorded in `ssh.semanage` first); write drop-in,
    Include line at the top of the main file when it does not include the drop-in, socket override when no
    generator follows `sshd_config`; `restorecon`; `sshd -t`; reload (or `daemon-reload` + restart `ssh.socket`);
    read back; banner and key exchange on every port. Any failure after the arming calls `rv_revert_now`.
  - Keep: probes again first; a failing new connection reverts and answers `probe_failed`. Answers `kept` or
    `already_reverted`. Revert-now answers `reverted` or `already_kept`. Only changes of module `linux_ssh` are touched.
  - `service_restart`: refused while a change is open or when `sshd -t` fails; restarts and probes.
- `hostkeys_apply.go`: `hostkey_regenerate` (old key sealed first; refused without `_credentialKey`; same type, RSA at
  least 3072; arm, write, `restorecon`, `sshd -t`, reload, then a key exchange must serve the **new** fingerprint;
  both keys come back sealed as `sealed: [{role, path, keyType, bits, fingerprint, publicKey, credentialId, keyId,
  enc, ct}]`) and `hostkey_restore` (parameter `privateKey` and `fingerprint`; mismatch refused before anything is
  armed; same key again is `unchanged`). Keys are cleared from memory; no result, error or call holds key text (tests
  scan for it).
- `probe.go`, `selinux.go`: probes, firewall reads, `semanage` handling.
- Floor `agent/sshmgr 75` added to `scripts/ci/check-coverage.sh` (package is at 80.8%).

## Proven
- Unit tests (root; `-race`): simulated sshd with first-wins, accumulation and Match, the real revert library under
  a real shell with stand-ins, a real SSH server on loopback for the key exchange. Covers preview never writes, every
  guard, arm-before-write (saved copy), exact restore after not keeping, probe failure and failing keep revert, a
  foreign open change refuses, socket override and generator, SELinux label recorded and removed, sealing opens only with
  the org key, restore refuses a wrong fingerprint, no key text anywhere.
- On 172.16.0.78 (Ubuntu 24.04, socket activation, generator) with `LoginGraceTime` only:
  preview changes nothing; apply armed, timer listed, new connection and key exchange answered, change not kept was
  reverted at the deadline and `sshd_config` + `sshd_config.d` hashes equal the start; apply, `systemctl restart ssh`
  inside the window, keep, keep again (`kept`), a second change and a restart refused with `revert_pending`; removal
  through the product; real refusals (`no_way_in`, `would_cut_session`, `address_not_here`). .79 (also Ubuntu 24.04,
  not Debian as the skeleton proof says): apply, not kept, reverted exactly. Both machines restored and cleaned.

## Decided in review
- Window: 60 to 1800 seconds, default 600 (the plan says 5-30 minutes; the console should offer that; the floor is lower
  so proofs can be short).
- `would_cut_session` means a signed-in user could not sign in again; a port that moves is only the warning
  `session_port_moves` (reload and a socket restart leave sessions running).
- Port change over firewalld/ufw/nft/iptables is refused only when the active firewall is read and does not allow it;
  an unreadable or unfollowable firewall (jump chains) does not refuse.
- `_credentialKey` is `{id, org, publicKey}` (org is needed for the seal's context; publicKey is base64 of the raw
  X25519 key). S2a/WP-K must inject that shape, or this reader must change. The seal uses the `escrowcrypto.SealRaw`
  context the server's `credentialContext` uses (`Device: credential`, `Volume: <credentialId>`, `Protector: secret`).
- `hostkey_restore` takes the key as the string parameter `privateKey`; the server must mark it `Secret`.

## Not done, and why
- `hostkey_backup` and user key pairs are S1c (`seal.go`); `sealPrivate` here is a small private helper S1c may replace.
- Not run on the 11 images, SELinux images, Rocky 9, or a distribution without systemd generator (the override path is
  unit-tested only). Port 2222 end to end, host-key regeneration and a restart of the whole machine inside the window
  were not run on a real machine (the brief limited the VMs to harmless settings).
- `change_keep` / `change_revert` reach any `linux_ssh` change; the firewall modules keep their own.
- `session_port_moves` and `selinux_install` are warnings in `guards` with `warn: true`.
