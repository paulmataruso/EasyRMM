# feat/roles-depth

For the changelog: two actions from ADR-0076's tables that had never been built.

* **DNS: delete stale records now** (`dns.scavenging_run`, tier 3, confirmed by the computer's name, step-up). Button on the DNS Server card. Proven on the test DC (the script ran and returned ok).
* **DHCP: restart the service** (`dhcp.service_restart`, tier 3, confirmed by the computer's name, step-up). Button on the DHCP Server card. Proven on the test DC: the service restarted and ran again; the server stayed unauthorized and both scopes stayed inactive.

Tests only: the catalogue pins, tier checks and guards (Go), and the two console dialogs sending the right action and confirmation (vitest).

Checked and not a gap: every other action in ADR-0076's DNS, DHCP, CA, file share and print tables has a script. `failover_get` is covered by `failover_list` (ADR amended). Alert kinds all exist.

Not done: nothing else found missing in these five roles. Active Directory is ADR-0075, not this ADR.
