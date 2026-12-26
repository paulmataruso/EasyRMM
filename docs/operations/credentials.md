# Credentials

Credentials are the logins, licence keys and Wi-Fi keys you keep for a
customer. They are on the **Credentials** tab of an organization and of a
site. A credential's secret is sealed in the [keystore](keystore.md) under a key
pair of its own for each organization; the database holds only ciphertext, so
a database dump, with or without `.env`, opens none of them. Design:
[ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md#credentials).

The keystore must be set up, open and recovery-verified before a credential can
be added or read. If it is not, the console says so.

## Who can do what

| | Read-Only | Technician and above |
|---|:-:|:-:|
| See that a credential exists: name, kind, web address, what it is used on | yes | yes |
| See the user name (`doc.credential_reveal`) | no | yes |
| Show or copy the secret | never | yes, with a second factor and a reason |
| Add, change, replace the secret, delete (`doc.manage`) | no | yes |

Writing a new secret does not need the right to read the old one, and the old
one is never shown when you edit.

## Adding one

**Add a credential**, give it a name and a kind, the user name and web address
if it has them, notes (not secrets), and the secret. Link it to the assets and
pages where it is used, so a technician looking at a switch finds its login.
The secret field hides what you type and is empty when you edit; leave it empty
to keep the stored one.

## The Active Directory account

The **Active Directory** card at the top of the tab holds one domain account for the organization, and one for any
site that needs its own. A site's account is used for that site's computers in place of the organization's. Write the
user name with its domain: `DOMAIN\user` or `user@domain.example`. Setting, replacing and removing it ask for your
second factor, and the password field only writes. Give it a delegated account with only the rights the work needs.

EasyRMM uses it in these places, reading it on the server for each job (each read is in the audit log):

| Where | How |
|---|---|
| Changes in a domain controller's [Directory view](active-directory.md) | automatically, when an account applies |
| Windows Backup to a network share | tick **Use the Active Directory account** (asks for your second factor) |
| Installing the agent in a domain-joined Windows Hyper-V machine, and cleaning up after it | tick **Use the Active Directory account** when asked for an account |

**Test on a domain controller** has an online controller sign in with the name and password and says whether they
were accepted. It needs the right to manage Active Directory, and it does not check what the account may do. Open a
controller's Directory view once before the first test.

A computer that is given the password can keep it: Windows stores a backup share's password in its backup policy, and
a Hyper-V host signs in to the machine with it. Change the password if such a computer may be compromised.

## Password manager references

If the MSP keeps a secret in its own password manager (1Password, Bitwarden,
Dashlane, Devolutions, Keeper, KeePass, LastPass, Passbolt or another), note
where, on the same tab under *Password manager references*, instead of storing
the secret here. A reference holds a name, the manager (a name of your own for
*Other*), the vault or collection, the item's name and ID, an `https://` link
that opens the item in the manager, notes and the assets it is for. It holds no
secret. EasyRMM never calls the manager: the link opens in your browser. Anyone
who can read the customer's documentation sees a reference; Technicians and
above add, change and delete them. A reference is found by its name when you
search; its vault, item, link and notes are never searched. The link may not
carry a user name, a query or a fragment. The audit log records a reference's
creation, change and deletion with the manager and the names of the fields
changed, never a value.

When a note or a page holds a line that looks like a password, the warning
offers to add a reference instead. Notes of a reference are checked the same
way.

## Showing and copying

Choose the eye or the copy button. The console asks for your second factor (an
authenticator code, a security key or a passkey, as for other sensitive actions)
and for a reason of up to 200 characters, which is kept in the audit log. It
offers the last reason you typed in that tab.

* **Show** displays the secret for 30 seconds, then hides it. It is dropped at
  once if you close the dialog, hide the tab or leave the page.
* **Copy** puts it on the clipboard and never shows it. Some browsers want
  the click to be close to the copy; if so, the console asks you to press
  **Copy now**.

Every read is one audit record (`credential.reveal` or `credential.copy`) that
holds the credential's ID, the reason and who read it, never the secret, the
user name or the name. The keystore writes its own line before the secret leaves
it, and an hourly check compares the two, so a read made without the console
is raised as an alert.

## Keys the system makes

Three kinds of credential are not typed in. The SSH key library, the SSH tab
and the CA backups store them, sealed in the keystore, and the "Add a
credential" form does not offer them:

| Kind | Holds | Read with |
|---|---|---|
| SSH key | a private key from the organization's key library, or one placed on a computer | the right to harden a computer (`device.harden`, Site Administrator and above) |
| SSH host key | a computer's host key, backed up before a change | `device.harden` |
| CA backup password | the password of a CA backup that holds its key | the right to manage the CA (`ca.manage`, Organization Administrator) |

A key or a backup password may hold up to 8,192 bytes. A typed credential holds
up to 1,000. A Technician sees these records in the list but cannot show them;
the "Show" button appears only for someone who may read that kind. Showing one
asks for a second factor and a reason and is recorded like any other read. The
list leaves out the SSH host keys of computers; tick "Show the SSH host keys of
computers" to see them.

## Limits

Per person: 20 reads in ten minutes. Per organization: 200 an hour. Past a
limit, reads are refused with a message, and a notice goes once to the
organization's administrators and the Super Administrators. The keystore has
limits of its own that hold even when the server's are skipped. Reads of
credentials are counted apart from reads of disk recovery keys, so daily use
never uses up the room for recovery keys.

A refused attempt (no permission, no second factor) is recorded as denied, at
most once per person, credential and ten minutes.

## What this does not protect against

Anyone who holds the permission and passes step-up can read and keep the
secret. A Super Administrator, or root on the host, can read every credential,
as the [threat model](../security/threat-model.md) says. The audit log shows who
read what; change a secret when people leave.

## Rotating the key, exporting and importing

An Organization Administrator finds these on the Credentials tab of the
organization, under *Key and export*. Each asks for your second factor and is
recorded in the audit log.

* **Rotate the key.** Every credential of the organization is sealed to one key
  that the keystore holds. *Rotate the key* makes a new one and the keystore
  moves each credential to it inside itself: no secret is shown to anyone, and
  each moved record is opened again under the new key before it replaces the
  old. The old key is kept, wrapped, until every credential has moved, and is
  then marked drained. If the keystore is away, the move waits and goes on by
  itself.
* **Export.** *Export credentials* asks for a passphrase twice (at least 12
  characters) and saves one file. The keystore opens each credential and seals
  it again under a key made from your passphrase (Argon2id and AES-256-GCM).
  The file holds no name, user name, address, note or secret in the clear, only
  the organization, the time, the number of credentials and their IDs. The
  keystore counts every exported record against its own limits (2,000 an hour
  and 4,000 a day for an organization) and the audit log holds one record with
  the count, never the passphrase. This file is the only way a customer's
  credentials leave. Keep the passphrase apart from the file: without it
  nothing can be read, and nobody can recover it for you.
* **Import.** *Import credentials* takes that file and the passphrase.
  *Check the file* has the keystore open every record and writes nothing: it
  tells you how many credentials would be restored and how many are already
  there. *Restore* then writes them, in one transaction. A secret goes straight
  from the file into the organization's key inside the keystore. A credential
  already in the organization is left as it is. The file also restores into
  another organization (a customer's new tenant): a credential whose ID another
  organization holds comes in under a new ID. Links to assets and pages come
  back where those still exist.

Where the organization has the two-person rule on (the one for recovery-key
reads, set on its Recovery keys tab), the button reads *Ask to export
credentials*: you give a reason, someone who may approve recovery-key reads
(not you) approves or denies on the same tab with a second factor, and then
*Export now* is yours for one hour and one export. Each step is recorded.

A customer's credentials never leave in the documentation export or as CSV.
