# The keystore

The keystore keeps the key that protects BitLocker and LUKS recovery keys. It
is a separate container with no network at all, reached only through a Unix
socket, so the EasyRMM server, its database and its backups never hold the
key. The design and its limits are in
[ADR-0081](../architecture/adr/0081-the-keystore.md).

The keystore is set up, opened after a restart and kept in the console, under
**Settings → Keystore**, by a platform administrator who confirms a second
factor first. Nothing needs a command at the host. **Nothing here has run
against a real BitLocker volume yet**, and restoring a keystore on a new host
is not built.

## What it does

* Windows agents with BitLocker read their recovery passwords themselves,
  seal each to your organization's escrow public key and upload the sealed
  record. The server stores it and has the keystore open it to check it
  matches; the server never sees the password. Linux agents do the same for
  LUKS where the organization turns that on.
* The device page shows, for each volume, whether its recovery key is
  *missing*, *pending*, *verified*, *stale* or in *conflict*.
* Escrow is off until the keystore is set up and its recovery proved.

## Setting it up

`setup.sh` creates the keystore's state directory (`EASYRMM_KEYSTORE_DIR`,
`/var/lib/easyrmm-keystore` by default), kept apart from the data root and the
deployment directory on purpose, and finds a host TPM if there is one. After
`docker compose up -d`, open **Settings → Keystore**. It takes two steps.

**1. Choose how the keystore's key is protected on the server.**

* **The server's security chip (TPM 2.0)**, offered when the host has one
  (`/dev/tpmrm0`). The key is sealed to it under a policy on Secure Boot's
  state (PCR 7), and the keystore opens by itself at every start. A firmware
  update or a Secure Boot key change makes the TPM refuse; the console then
  says *TPM policy changed* and the recovery bundle is the way back. A virtual
  machine's TPM belongs to whoever controls the hypervisor.
* **A passphrase** of at least 16 characters. After every start (including
  every upgrade) the keystore is closed until a platform administrator types
  the passphrase under **Settings → Keystore**. While it is closed everything
  else works, and agents still upload (the records wait as *pending*).
* **A key file on the server**, for a host with neither a TPM nor anyone at
  restarts. The keystore opens by itself; the console shows a standing
  warning, because a copy of the host's disk opens it.

**2. Save the recovery code and the recovery bundle, and finish.** The console
shows the **recovery code** once (it is stored nowhere) and offers the
**recovery bundle** as a download. **Finish setting up** waits until the
bundle has been downloaded and you say both are saved. Nothing is typed back:
the keystore opened the new bundle with the code itself when it made them, so
that the two restore its key is already proved, and only then does it protect
anything.

What that does not prove is that the code you wrote down is the right one.
**Check the recovery code**, on the same page, types it back against the
bundle at any time; do it once if you copied the code by hand.

A setup that was left before it was finished shows as *not finished*. If you
saved the code, finish it there (the bundle can be downloaded again); if not,
**Start over** deletes the keystore's key (it has protected nothing yet) and
begins again with a new code. Once a setup is finished the keystore can never
be started over. A keystore that 1.0.0-rc.6 set up and left unfinished asks
for the code once, because that version did not check its bundle itself.

The same page makes a new key version (**Make a new key version**), offers
each version's bundle again, and starts using a new version once its bundle
has been downloaded. The recovery code is the same for every version.

### Who can, and what passes through the server

Only an account with the platform's settings permission (a Super
Administrator), after a step-up, and each of these is in the audit log
(`keystore.set_up`, `keystore.unseal`, `keystore.recovery_confirm`, `keystore.recovery_verify`,
`keystore.bundle_download`, `keystore.start_over`, `keystore.new_version`)
without the passphrase or the code. The keystore itself counts wrong
passphrases and codes from the console: after 5 within 10 minutes it refuses
another until the oldest is 10 minutes old.

Setting up in the console means the passphrase and the recovery code pass
through the EasyRMM server once, over the keystore's socket, on their way to
or from your browser. The server stores neither. If your threat model includes
a server that is already compromised at that moment, keep these at the host:

```bash
# deploy/.env
EASYRMM_KEYSTORE_CONSOLE_SETUP=off
```

The keystore then refuses every one of them from the server, the console says
so, and the host commands are the only way:

```bash
./scripts/easyrmm-keystore init                       # asks as the console does
./scripts/easyrmm-keystore unseal                     # after a restart, passphrase mode
./scripts/easyrmm-keystore verify-recovery --bundle FILE
./scripts/easyrmm-keystore new-version
./scripts/easyrmm-keystore status
```

At the host, `init` chooses the TPM where there is one and a passphrase
otherwise; the key file needs `EASYRMM_KEYSTORE_MODE=file`. The host commands
work with console setup on, too.

## The three things to keep apart

Keep these in three different places:

1. **The database dump** (and the rest of the [backup](backup-restore.md)):
   it holds wrapped keys and sealed records, and opens nothing by itself.
2. **The recovery bundle** (`recovery/kek-v*.bundle`): copy it to offline
   storage when it is made. It opens nothing without the code.
3. **The recovery code**: a password manager or a safe, never with the bundle.

The code is not inside the bundle, on purpose. The keystore keeps a copy of
every bundle in its state directory on the server, and a downloaded bundle is
an ordinary file that gets copied about; a bundle that carried its own code
would let any copy of it, or of the server's disk, open every recovery key,
whatever protects the keystore's key. The bundle is the lock and the code is
its key.

Together, bundle and code open everything. If the host and its TPM are lost
and the bundle or the code is also lost, the escrowed keys are gone. The
state directory is not in the updater's backup or the backup guide's commands
on purpose. A restore command for a new host is not built yet; until it is, a
keystore cannot be moved to another machine.

## What it does not protect against

Root on the keystore's host can ask the TPM to unseal, or read the keystore's
memory. The design keeps the recovery keys of **offline, stolen or dead
devices** safe from database dumps, backups and lower roles. Anyone who may
run scripts or open a terminal on an *online* device can reach its BitLocker
recovery key through the device itself; the keystore's permission does not
change that.
