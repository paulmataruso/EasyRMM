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

A customer's credentials leave only through the keystore, never in the
documentation export or as CSV. Rotating the credential key of an
organization is not built yet; [Keystore](keystore.md) says how the escrow key
rotates.
