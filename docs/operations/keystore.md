# The keystore

The keystore keeps the key that protects BitLocker and LUKS recovery keys. It
is a separate container with no network at all, reached only through a Unix
socket, so the EasyRMM server, its database and its backups never hold the
key. The design and its limits are in
[ADR-0081](../architecture/adr/0081-the-keystore.md).

The keystore is set up, opened after a restart and kept in the console, under
**Settings → Keystore**, by a platform administrator who confirms a second
factor first. Nothing needs a command at the host. **Nothing here has run
against a real BitLocker volume yet.**

## What it does

* Windows agents with BitLocker read their recovery passwords themselves,
  seal each to your organization's escrow public key and upload the sealed
  record. The server stores it and has the keystore open it to check it
  matches; the server never sees the password. Linux agents do the same for
  LUKS where the organization turns that on.
* The device page shows, for each volume, whether its recovery key is
  *missing*, *pending*, *verified*, *stale* or in *conflict*.
* Escrow is off until the keystore is set up and its recovery proved.
* It also holds the key that seals the [credentials](credentials.md) you store
  for a customer (a key pair of its own for each organization, never the one
  that opens recovery keys). An Organization Administrator can rotate that key
  and export or import the credentials as an encrypted file from the
  organization's Credentials tab; the keystore does each inside itself and
  counts the exported records against its own limits.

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

**2. Save what restores the keystore, and finish.** The console shows the
**recovery code** once (it is stored nowhere) and offers two ways to keep what
a restore needs:

* **The recovery file**: one file with the code and every key version's
  bundle in it. It alone restores the keystore, so whoever has it can open
  every recovery key. Keep it offline (an encrypted stick, a safe), never on
  the server and never with its backups. Your browser makes it: the keystore
  gives the bundles, the code is added on your computer, and the server never
  holds the two together.
* **The code and the bundle, kept apart**: write the code down and download
  the bundle only. Neither opens anything alone.

**Finish setting up** waits until one of them has been downloaded and you say
it is saved. Nothing is typed back: the keystore opened the new bundle with
the code itself when it made them, so that the two restore its key is already
proved, and only then does it protect anything.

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
has been downloaded. The recovery code is the same for every version. A
recovery file holds the versions there were when it was made: after a new
version, download a new one.

**Download the recovery file**, on the same page, makes the one file at any
later time. It asks for the recovery code, checks it against the keystore, and
only then makes the file.

## Restoring

A restore gives the keystore its keys back from the recovery file, or from a
bundle and the code, and puts them under a protection you choose then. It is
under **Settings → Keystore** in two places:

* **A server that replaces one whose keystore was set up.** Restore the
  [backup](backup-restore.md) first. The keystore page then says the keystore
  is not set up: choose **Restore from a recovery file**, not a new setup (a
  new setup makes new keys, which open nothing in the restored database). Give
  the recovery file, or a bundle and the code. The recovery keys the database
  holds open again.
* **A keystore that is set up and cannot open**: the passphrase is lost, or
  the TPM refuses after a firmware or Secure Boot change. Choose **Restore
  with the recovery code**. The code alone does, because the keystore still
  has its bundles; the old passphrase stops working.

A keystore that is open is never restored over. A restore needs the same
permission and step-up as the setup, and is in the audit log
(`keystore.restore`).

**Bundles downloaded with 1.0.0-rc.6 or rc.7 cannot restore a keystore on
another server.** A key comes back from three things: its bundle, the code,
and a salt the code is stretched with, and those versions kept the salt in the
keystore's state on the server only. From 1.0.0-rc.8 every bundle and the
recovery file carry it. If you set a keystore up before that, download the
recovery file, or the bundles again, after upgrading.

A restored keystore knows only the versions the file had. Recovery keys that
were escrowed under a version made after the file are not readable until a
file with that version is restored.

### Restoring only some key versions

A server that is down cannot show a page, so this is a host command. Use it
when you hold the bundles of some versions only, or want the current version
back first:

```bash
./scripts/easyrmm-keystore restore --file FILE --versions 2,3   # only these versions
./scripts/easyrmm-keystore restore --file FILE --partial        # every version a bundle can be found for
```

The versions left out are kept as **lost**. **Settings → Keystore** then shows
a red notice, *Key version v1 not restored*, with the organizations whose
recovery key reads are off because of it. Nothing else is affected: new keys
are escrowed under the versions that came back. A lost version never gets its
number again.

To bring a lost version back later, use **Restore lost versions…** under the
red notice: choose the recovery file and give the recovery code (a step-up is
asked; it is in the audit log as `keystore.restore_lost`). The file goes to the
keystore and is not kept by the server. If the server is down, run
`easyrmm-keystore restore --file FILE` at the host instead. The keystore stays
open while either does, and the notice goes away.

### Checking the recovery keys after a restore

After a restore from this page, EasyRMM has the keystore open every recovery
key it holds, to see that it still opens. **Settings → Keystore → Recovery
keys after a restore** says, for each computer, which keys are fine and which
are not:

* **fine**: the restored keystore opens it.
* **escrow it again**: it does not open. The computer's protector probably
  changed after the backup was made. Choose **Ask this device to escrow
  again** (or **Ask every device**). Each such key is sent again the next time
  the computer reports, which needs it to be online; the page shows *waiting
  for the device* until it has.
* **cannot be opened**: the key that protects the organization's recovery
  keys was not brought back, because the restore file lacks a key version. Sending the key again cannot help. Restore a
  recovery file that has every version.
* **not escrowed**: the computer reports a recovery key that nothing is kept
  for, for example one made after the backup was taken. There is nothing to
  choose: the computer is asked for it the next time it reports.

If you restored at the host (`easyrmm-keystore restore`), or want a second
look, choose **Check every recovery key again**. The keystore must be open.
These steps need the same permission and step-up as the rest of this page and
are in the audit log (`keystore.recheck_started`, `keystore.recheck_failed`,
`keystore.reescrow_requested`). No key is shown or sent.

### Changing how the key is protected

With the keystore open, **Change how the key is protected** (Settings →
Keystore) moves it between the security chip, a passphrase and the key file,
or to a new passphrase, with no restore. A keystore protected by a passphrase
asks for it first. The keystore seals its keys again itself; they are never
shown. The recovery code and the recovery file do not change and still restore
it. The keystore must be open, so after a restart unseal it first. The change
is in the audit log (`keystore.change_protection`, with the new protection and
never a passphrase).

### Old key versions

**Make a new key version** (Settings, Keystore) makes the next key and its
recovery bundle. Download the bundle, then **Start using** the version: new keys
are wrapped by it, and every organization key moves to it by itself. The old
version stays.

**Destroy version N** removes an old version's key and recovery bundle for good.
It is offered only for a version older than the one in use, only when no
organization key is wrapped by it, and only 30 days after a newer version took
over (a backup made earlier may still need it). It asks for the recovery code and
a second factor and is audited. A backup that held keys wrapped by the destroyed
version cannot be opened by this keystore afterwards.

### Turning BitLocker on with a PIN

In **Turn on BitLocker**, tick **Ask for a PIN every time the computer starts**
and type a starting PIN (6 to 20 digits) twice. EasyRMM does not keep it: tell
the user to change it at the first start. The computer's policy must allow it
(Group Policy "Require additional authentication at startup", with a TPM and PIN
allowed); if it does not, nothing is changed and the dialog says so.

### Suspending, resuming, turning off, adding or replacing a recovery key, and backing up

On a computer's **Disk recovery keys** card, **Manage** opens one dialog for an encrypted Windows volume. Choose:

* **Suspend protection** (for 0 to 15 restarts; 0 until resumed), for a firmware update. **Resume protection** turns it on again. A suspended volume shows a **Suspended** badge.
* **Turn off BitLocker (decrypt)**: the disk is decrypted in the background.
* **Add a recovery password** keeps the existing ones. **Replace the recovery password** adds a new one and removes the old only after the keystore verified the new one.
* **Back up to AD DS** (a domain member) or **Back up to Entra ID** (a computer joined to it).

Each asks for the computer's name typed and your second factor, and is recorded. None shows a key. On a Linux computer with an escrowed LUKS volume, **Manage** offers **Rotate the recovery key**, which the agent carries out at its next report (within the hour). A key you read is rotated on its own.

### The encryption report

The **Encryption** tab of an organization, site or group lists every encrypted volume: its state, method, protectors, whether its recovery key is escrowed and verified, and when it was last rotated, with the history of changes below (kept a year). Older agents do not report the method or protector types; those columns say "Not reported" until the agent is updated.

### Who can, and what passes through the server

Only an account with the platform's settings permission (a Super
Administrator), after a step-up, and each of these is in the audit log
(`keystore.set_up`, `keystore.unseal`, `keystore.recovery_confirm`,
`keystore.recovery_verify`, `keystore.bundle_download`,
`keystore.recovery_file_download`, `keystore.restore`, `keystore.start_over`,
`keystore.new_version`, `keystore.change_protection`)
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
./scripts/easyrmm-keystore init --generate            # passphrase mode: six words made for you
./scripts/easyrmm-keystore unseal                     # after a restart, passphrase mode
./scripts/easyrmm-keystore verify-recovery --bundle FILE
./scripts/easyrmm-keystore new-version
./scripts/easyrmm-keystore restore --file FILE         # a new host; FILE in the state directory
./scripts/easyrmm-keystore restore                     # a lost passphrase: the code alone
./scripts/easyrmm-keystore restore --file FILE --versions 2,3   # only some key versions; --partial for what can be found
./scripts/easyrmm-keystore status
```

A **generated passphrase** is six words chosen at random from the
[EFF large word list](https://www.eff.org/deeplinks/2016/07/new-wordlists-random-passphrases)
(CC BY 3.0, about 77 bits), joined by hyphens. In the console, choose
**A passphrase** and press **Generate six words for me**; at the host, add
`--generate` to `init` or `restore`. It is shown once and kept nowhere: write
it down, and type it back at the host to show you have it.

At the host, `init` chooses the TPM where there is one and a passphrase
otherwise; the key file needs `EASYRMM_KEYSTORE_MODE=file`. The host commands
work with console setup on, too.

## When the keystore is sealed

With passphrase protection (a server with no TPM), the keystore is sealed after
every restart or upgrade until someone with the right to manage settings types
the passphrase under **Settings → Keystore**. A sealed keystore still lets the
console **seal** new secrets: an SSH key it has just made, a backup's password.
Sealing needs only the organization's public key, which the server holds. What
it cannot do while sealed is **open** a secret: restore a key, show one, or read
a CA backup's password.

| What you want | The keystore must be |
|---|---|
| Make an organization's key (the first time) | open, with its recovery check finished |
| Seal a new secret (back up, generate, import a key) | set up, and the organization's key must already exist; sealed is fine |
| Open a secret (restore, show, a CA backup's password) | open, with its recovery check finished |

Pages that seal or show keys say which case you are in:

* **Not set up:** "Keys cannot be backed up yet: the keystore is not set up."
* **Sealed, the organization has its key:** "New backups still work; restoring
  or showing a key needs the keystore open."
* **Sealed, no key yet:** "The keystore must be open once to make this
  organization's key." Open it once; after that, sealing works while it is sealed.
* **Cannot be reached:** "The keystore cannot be reached."

A key sealed on a computer or by the server is tied to the organization's key
that is current at that moment. If an administrator rotates the organization's
key while a job is running, the store is refused with "The organization's key
changed while this was made. Try again." and the job runs again with the new key.

## What to keep, and where

Two things must never be in one place: **the database backup** (it holds the
wrapped keys and the sealed recovery keys, and opens nothing by itself) and
**what restores the keystore**. Together they open every recovery key.

What restores the keystore is either:

1. **The recovery file**, alone. One thing to keep, and one thing to lose: it
   opens the keystore's keys by itself. Offline, encrypted or locked away, and
   never on the server, in its backups, in mail or on a shared drive.
2. **The recovery bundle and the recovery code**, in two places: the bundle on
   offline storage, the code in a password manager or a safe. Either one alone
   opens nothing.

The code is never inside a bundle, and the keystore never writes it anywhere.
The keystore keeps a copy of every bundle in its state directory on the
server; a bundle that carried its own code would let a copy of the server's
disk open every recovery key, whatever protects the keystore's key. The
recovery file holds the code because your browser put it there, on your
computer, at your request.

If the server is lost and so is the recovery file, or the bundle, or the code,
the escrowed keys are gone. The keystore's state directory is not in the
updater's backup or the backup guide's commands on purpose.

## What it does not protect against

Root on the keystore's host can ask the TPM to unseal, or read the keystore's
memory. The design keeps the recovery keys of **offline, stolen or dead
devices** safe from database dumps, backups and lower roles. Anyone who may
run scripts or open a terminal on an *online* device can reach its BitLocker
recovery key through the device itself; the keystore's permission does not
change that.
