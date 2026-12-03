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
* BitLocker (ADR-0081): left unbuilt, as the ADR itself lists: TPM+PIN in `enable`, `destroy-version` and the retention that destroys a drained organization key, a console request for a KEK rotation. Each needs the native agent, the keystore and a TPM; `enable` also refuses a domain controller. Not proven anywhere; needs a full instance and a TPM VM.
* Group Policy skipped (another branch).

## Needs a second test DC (tests only)

AD replication partners and failures, a read-only controller, controller selection across several DCs, DHCP failover relationships (`failover_create`, `failover_replicate`), and the 20,000-object bound. Written from documented output, run only in tests.
