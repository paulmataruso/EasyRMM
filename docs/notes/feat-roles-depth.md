# feat/roles-depth

For the changelog: two actions from ADR-0076's tables that had never been built.

* **DNS: delete stale records now** (`dns.scavenging_run`, tier 3, confirmed by the computer's name, step-up). Button on the DNS Server card. Proven on the test DC (the script ran and returned ok).
* **DHCP: restart the service** (`dhcp.service_restart`, tier 3, confirmed by the computer's name, step-up). Button on the DHCP Server card. Proven on the test DC: the service restarted and ran again; the server stayed unauthorized and both scopes stayed inactive.

Tests only: the catalogue pins, tier checks and guards (Go), and the two console dialogs sending the right action and confirmation (vitest).

Checked and not a gap: every other action in ADR-0076's DNS, DHCP, CA, file share and print tables has a script. `failover_get` is covered by `failover_list` (ADR amended). Alert kinds all exist.

Not done: nothing else found missing in these five roles. Active Directory is ADR-0075, not this ADR.

## AD, Defender and Backup

* **AD: change a user's sign-in name (UPN) and account expiry date, or remove the expiry** (`active_directory.user_set`: `upn`, `accountExpires`, `noExpiry`). Proven on the test DC: a throwaway user was given a UPN and an expiry of 2030-06-15, the expiry was removed, and the user was deleted.
* Tests only: the date validation and the dialog typechecks.
* Audited and nothing missing: Defender (ADR-0074) and Windows Backup (ADR-0077): every action and alert kind in their tables exists. Not audited: LAPS, firewall, BitLocker, Group Policy, NTP.
* **AD: account expiry when creating a user** (`user_create` `accountExpires`; date field in the create dialog). Proven on the test DC (user made with expiry 2031-02-03, then deleted). Vitest tests now cover the edit dialog (UPN, expiry set, expiry removed) and the create date.

## LAPS, firewall, BitLocker, NTP

* LAPS and NTP (ADR-0086) and the Windows firewall (ADR-0089, with templates, presets and drift): every action in the ADR exists. Nothing to build.
* BitLocker (ADR-0081), built in a later pass:
  * **TPM and PIN in `enable`** (`protector: tpm_pin`, `pin` as a secret parameter, the agent refuses early when the computer's policy does not allow a startup PIN). Tests only: agent unit tests against a WMI stand-in, and the server-to-agent integration test (secret sealed, delivered once, PIN in no audit or job row). The domain Win11 VM (172.16.0.74) has no TPM (`Get-Tpm`: TpmPresent False), so nothing was run there and no PIN protector was added.
  * **Destroy an old KEK version** (`POST /keystore/versions/{n}/destroy`, recovery code, step-up, audit, 30-day retention, refused while keys use it). Proven by unit tests of the keystore, integration tests (real keystore on a real socket, real database) and console tests; not on a real computer (it is a server feature).
  * **Console KEK rotation request**: already built ("Make a new key version"); nothing to add.
  * **Destroy a retired organization escrow key** (`POST /organizations/{id}/keystore/retired-keys/{keyId}/destroy`): console button on the organization's Recovery keys tab, step-up, audit, refused while a record needs the key and for 30 days after it drained. Integration test on a real database and keystore; console test. Not on a real computer.
  * Not built, by decision: the host command `easyrmm-keystore destroy-version` (console only). TPM+PIN stays tests-only; no vTPM was added to the VM (it needs a vCenter key provider).
* Group Policy skipped (another branch).

## Needs a second test DC (tests only)

AD replication partners and failures, a read-only controller, controller selection across several DCs, DHCP failover relationships (`failover_create`, `failover_replicate`), and the 20,000-object bound. Written from documented output, run only in tests.
