# ADR-0126: Several saved accounts per level, a default, and a choice at connect time

* Status: Accepted and built (2026-12-26).
* Asked for by the owner (2026-12-26): "I would also like you to add a Default RDP Credentail card, so the user can add
  RDP creds. Then whenever a user selects RDP they can ether type there creds or select from a dropdown of the saved RDP
  creds(Needs 2FA tho so passkey)".
* Amends: [ADR-0108](0108-one-click-hyper-v-access-and-saved-accounts.md) (one account per level, purpose and scope; no
  question before a session) and [ADR-0079](0079-saved-rdp-credentials.md).

## Decisions

* **D1 Several accounts per slot.** A slot is a level (organization, site or group), a purpose (`host` or `guest`), a
  scope (personal or shared) and, for a personal account, the person. It holds any number of accounts, told apart by
  label (not case sensitive). Migration `00236` replaces the two unique indexes of `saved_accounts`. A device's own
  credentials (`device_rdp_credentials`) stay one personal and one shared.
* **D2 One default per slot.** `saved_accounts.is_default`, at most one per slot by a partial unique index. The first
  account of a slot is its default; deleting the default makes the oldest that remains the default. Every account there
  was before the migration is the default of its slot.
* **D3 Resolution returns all.** The order is unchanged (device, group, site, organization; personal before shared), with
  each slot's default first. The first is still what a session uses when nobody chooses (`credential: {auto: true}` and
  the Hyper-V agent install).
* **D4 A choice before a browser session**, replacing "there is no question first". One shared component lists every
  account that applies (label, domain and user name, where it comes from) and **Type an account**. A device's remote
  desktop and a Hyper-V guest's ask whenever at least one saved account applies; a Hyper-V console stays one click unless
  more than one applies. With none, nothing changes. A reconnect of a device session asks again. In a Hyper-V window,
  **Try again** keeps the chosen account and **Use another account** asks again.
* **D5 What is chosen first.** The first account when it is its slot's default; else (a device's own credential, which has
  no default mark) the account this person last connected with on that computer, kept by id only in the browser's
  local storage; else the first.
* **D6 The second factor is unchanged.** Connecting with a saved account goes through the existing saved-id path, which
  needs a passkey or authenticator code (or the single sign-on provider's) within the last 5 minutes, checked by the
  server and again by the gateway. Adding, editing, setting a default and deleting step up too. No route returns a
  password; an edit may leave the password empty to keep the saved one. A typed password is stored only when
  **Save this account for next time** is ticked.
* **D7 One place to edit.** The accounts of an organization and a site are two cards on their **Credentials** tab (remote
  desktop accounts, Hyper-V host accounts). The **Remote access** tab keeps the organization's shared switch and points
  there. A group has no Credentials tab, so the same cards are on its Remote access tab.
* **D8 The Remote Desktop app is unchanged.** A `.rdp` file through the gateway carries no account; Windows asks. A saved
  password cannot be handed to it safely.

## Consequences

* `PUT /saved-accounts` now adds an account; `PUT /saved-accounts/{id}` changes one and
  `PUT /saved-accounts/{id}/default` makes it the default, audited as `rdp_credential.default_changed`.
* Going down from migration `00236` keeps only each slot's default.
