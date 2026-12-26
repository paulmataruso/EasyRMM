# Active Directory

The Directory view of a domain controller (a view of the device's Roles tab) reads the domain from that controller
and makes the everyday changes ([ADR-0075](../architecture/adr/0075-active-directory.md)). Reading needs
`ad.view`.

## Trusts

The Trusts section lists the domain's trusts: partner, type, direction, whether it is transitive, SID filtering,
selective authentication, and when it was created and last changed. A single domain with no trusts, which is most
networks, shows "This domain has no trusts".

**Verify** runs two checks on the controller:

| Check | What a success means | What to look at when it fails |
|---|---|---|
| Partner controller | DNS and the network lead to a domain controller of the partner. | Conditional forwarders or DNS zones for the partner, firewall, VPN. |
| Secure channel | This controller authenticated to the partner with the trust's password. | The status number shown; then the trust in Active Directory Domains and Trusts. |

The secure channel can only be checked from the trusting side. For an incoming-only trust, verify on a controller
of the partner. If the channel does not work, Windows tries to rebuild it during the check; the trust is not
changed. A success does not mean that a particular person can open a particular folder.

Trusts are not created, removed or changed here
([ADR-0133](../architecture/adr/0133-trusts.md)).
