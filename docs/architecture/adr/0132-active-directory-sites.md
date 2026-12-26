# ADR-0132: Active Directory sites and services

* Status: Accepted (2026-12-26); built.
* Builds on: [ADR-0075](0075-active-directory.md) (the module, how its scripts run and which controller changes a
  domain) and [ADR-0073](0073-windows-management-modules.md) (the framework).

## Context
ADR-0075 manages users, groups and computers. Sites, subnets and site links, which decide which controller a
computer uses and how controllers replicate, could only be changed with Windows' own tools.

## Decision
A "Sites" section on a controller's Directory view.

* One read, `sites_read`: sites with their controllers, subnets, site links (sites, cost, interval, whether a
  schedule limits the hours), the inter-site topology generator, and which servers an administrator made preferred
  bridgeheads. Bridgeheads that the directory picks by itself are not read. The answer is cut to 100 sites, 250
  subnets and 100 links, and says when it is.
* Changes: create (in an existing site link), rename and delete a site; create, move and delete a subnet; change a
  site link's cost, interval and sites.
* All of it is in the forest's Configuration partition. Every change needs `ad.manage`, a step-up and the typed name,
  says in the dialog that it affects the whole forest, and records what was there before and after in the audit log.
* Refused: deleting `Default-First-Site-Name`; deleting a site that holds server records or subnets; a change to a
  link's sites that would leave a site with controllers in no link; a link of fewer than two sites.
* A new site that cannot be added to its site link is removed again, because a site in no link never replicates.
* A new subnet must be a network address with its prefix length in the usual written form (IPv4 or IPv6); an
  existing one is named as the directory has it.

Not included: creating or deleting site links, link schedules, site link bridges, choosing bridgeheads, moving a
controller to another site.

## Consequences
The directory's rights decide who may do this: it normally takes an Enterprise Administrator (or the forest root's
Domain Administrator). The computer account of a controller in another domain is refused, and the organization's
Active Directory account or one typed for the request is used as for the other writes.
