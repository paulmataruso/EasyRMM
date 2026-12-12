# fix/ssh-contract (rc.39 proof rows S1, S2, S9, S11-S14)

Causes, each proved by a failing contract test or by the agent's real output on the Linux test computer:

- **S1, S2:** the agent printed its own shapes (`settings[{key,values}]`, `unit` object, `hostKeys[].type`, `keys[].type`,
  `users.next`, sessions `peer/localPort`); the server's strict decode (`types.go`) refused them. Fixed in the agent
  (`wire.go`), the server types are the contract (ADR-0102). Two fields the agent had and the server lacked were added
  to the server (`configError`, `problem`, `notAllowed`).
- **S9:** `AuthKeysPanel` sent `line`/`id`; the catalog wants `key`/`keyId`. The same kind of mismatch: `userkey_generate`
  `keyType` (catalog `type`), `userkey_backup` `path` (catalog `name`), `hostkey_regenerate` `keyType` (the catalog had
  no `path`, which the agent needs). The console now builds every request in one place (`requests` in `sshApi.ts`).
  The success toast read `added`; the result says `changed`.
- **S11/S12:** the agent decoded `{settings, specSha}` strictly; the server sends flat catalog parameters. The agent now
  takes the catalog's parameters (`fromWire`). Its own limits matched the catalog by chance in all but two places
  (`MaxSessions` 100 vs 1000, `LogLevel DEBUG`): aligned. The digest is optional.
- **S13/S14:** the agent named sealed keys' types `ssh-ed25519`; `checkSealed` accepts `ed25519|ecdsa|rsa`, so the result
  hook failed and the server answered 500 for every sealed backup. Fixed in the agent; `TestSealedKeysOfTheAgentAreStorable`
  fails with the old name; the integration test replays the real answers through the hook into credentials and `ssh_keys`.
- Found on the way: `change_status` (sent by the server for every change) was not an action of the agent; a revert of
  an already kept change answered `already_kept`, a state the server refuses; the deadline was the library's
  `2026-12-12 10:00:00 UTC`, which the server cannot parse (so no deadline was ever recorded); a removal's preview named
  the drop-in as the source of the default value.

Proof on 172.16.0.79 (the agent's code from this branch, run by a throwaway harness binary as root in
`/tmp/easyrmm-sshcontract-*`, not through the installed agent, which still has the rc.39 code): preview, apply with
keep, apply with the automatic revert (LoginGraceTime 80 came back to 90 after the window), `userkey_generate` with
backup, `userkey_backup`, `hostkey_backup` (three sealed host keys). Apply and keep were proved again to remove the
test setting. Left as found: `sshd_config`, `sshd_config.d/*`, both `authorized_keys` match their first sha256; `sshd -T` is
identical; the generated key pair and the staging folder are removed. The host keeps three records under
`/var/lib/easyrmm-change` (product-managed, kept/reverted).

The installed agent on .79 still retries the two failed results from rc.39. After the release the server accepts the
(old-shaped) report only if it is still valid: the agent's old answers carry `ssh-ed25519`, so they will be refused
again until they expire; new runs report correctly.

Not proved: `hostkey_regenerate` and the two restores on a computer (agent tests only); the end-to-end path through the
server and console, which the rc.40 proof must show: SSH tab status and users, preview, apply and keep, add and remove
an authorized key, `userkey_generate` and `hostkey_backup` stored in the keystore.
