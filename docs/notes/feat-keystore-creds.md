# Notes for the integrator: keystore and saved RDP credentials (ADR-0081, ADR-0079, branch feat/keystore-creds)

## Changelog lines

* Keystore: a generated six-word passphrase (EFF large word list, CC BY 3.0, credited in
  `THIRD_PARTY_NOTICES.md`). The console's setup, restore and change-protection forms have **Generate six words
  for me**; at the host, `easyrmm-keystore init --generate` and `restore --generate`.
* Keystore: a partial restore at the host (`easyrmm-keystore restore --file FILE --versions 2,3` or `--partial`).
  The versions left out are kept as lost; Settings > Keystore names them and the organizations whose recovery key
  reads are off. A later `restore --file` with a file that has them brings them back into the open keystore.
* Saved RDP credentials: a shared credential per computer (ADR-0079 slice 4). Off until an organization
  administrator turns it on (new organization tab *Remote access*, second factor asked). New permissions
  `device.rdp_credentials.use` (technicians and above) and `device.rdp_credentials.manage_shared` (site
  administrators and above). A person's own credential is chosen first. A shared credential unused for 180 days
  is flagged, not deleted.
* Saved RDP credentials are sealed again under the current secrets key within the hour of a key rotation
  (slice 5), so the old key can be dropped from `EASYRMM_SECRET_KEYS_PREVIOUS`.

## Migration

* `server/migrations/97101_rdp_shared_setting.sql` (`rdp_org_settings`). Renumber at integration.

## Implementation status rows

| Item | State |
| --- | --- |
| ADR-0081 generated six-word passphrase (host + console) | built, tested (unit, vitest) |
| ADR-0081 partial restore (host), lost versions in the console status | built, tested (unit with a real keystore, vitest, one SQL read) |
| ADR-0079 slice 4 shared level (switch, permissions, API, dialog, chooser) | built, tested (PostgreSQL, HTTP, vitest) |
| ADR-0079 slice 5 re-seal of saved passwords after a key rotation | built, tested (PostgreSQL) |
| ADR-0079 move to the keystore (`sealed_format`) | not built (decided in review: stays with the Sealer) |

## Proven where

Tests only. No real computer: nothing was signed in to with a shared credential, and no keystore was restored on
a host by hand. Go: `keystored`, `keystore`, `rdpcreds`, `rbac`, the keystore command, the two HTTP packages,
`app` (integration, PostgreSQL). Web: `keystore.test.tsx`, `rdpShared.test.tsx`, `rdpCredentials.test.tsx`,
`levelTabs.test.ts`; `tsc --noEmit` clean.

## Not done, and why

* No Playwright spec for the new screens (package P9 owns the keystore host spec).
* The console cannot start a partial restore: the server is down when it is needed, so it is a host command; the
  console only shows the status. Bringing a lost version back is also a host command.
* The lost-version notice depends on the database's organization keys; credential keys (`credential_secrets`)
  wrapped by a lost version are not counted separately.
* A shared credential is not listed in the device's Remote menu outside the RDP page (ADR-0079 section 9 lists a
  Remote menu entry; the RDP page's dialog is where it is managed).
* `docs/security/rbac.md` has the two new permissions; the `.manage_shared` default (site administrators) is
  "decided in review", since the ADR said "administrators".
