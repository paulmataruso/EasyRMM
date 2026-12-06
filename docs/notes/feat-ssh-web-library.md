# S3b: SSH keys page (`feat/ssh-web-library`)

## Built
- New organization tab "SSH keys" (`?tab=ssh-keys`): `web/src/pages/organizations/tabs/SshKeysTab.tsx`, one line in
  `levelTabs.tsx`.
- Table of the library (name, type, fingerprint, private key sealed or public only, origin and date), with the one
  right-click `RowMenu`: copy public key, add to a computer, show private key, download private key, rename, delete.
- Dialogs: make a key (Ed25519, ECDSA 256/384/521, RSA 3072/4096), import (private or public), rename, delete (name
  typed, step-up by the client), deploy (Linux computers of the organization, account name), show/download.
- Show and download ask for a reason and the key's name typed; step-up comes from the API client's handler. A shown key
  lives in dialog state only, hides after 30 s, and is dropped when the tab is hidden. A download is saved as
  `id_<type>`.
- Keystore: `KeystoreNotice` is shown; saving works while sealed; show and download are disabled unless `canOpen`.
- No access: someone without `device.harden` at the organization, or a 403 on the list, gets a "No access to the key
  library" state, not an error.
- Tests: `web/src/pages/organizations/sshKeysTab.test.tsx` (11) and a `levelTabs.test.ts` case.

## Decided in review
- The tab permission is `device.view` (so the tab is visible to site-level people and says "no access"); the real gate
  is `device.harden` at the organization, checked in the tab and by the server.
- `RevealSecretDialog` reads a credential by ID through `/credentials/:id/secret`. A library key uses its own routes and
  needs the name typed, so the tab has its own dialog with the same look, reason field and 30 s limit
  (`REVEAL_SECONDS` is imported). Folding both into one component would mean editing a shared file.

## Proven / not done
- Proven in vitest, `tsc` and the UI lint only. Nothing run against a real server.
- Deploy sends one computer at a time. It answers `ssh_not_available` until the integrator wires
  `SetDeployer` (see S2b follow-ups); the dialog shows that message.
- Deploy runs as a job; the dialog does not follow it, it points to the computer's SSH tab.
