# Active Directory

The **Directory** view on a domain controller ([ADR-0075](../architecture/adr/0075-active-directory.md)).

## Sites and services

The **Sites** section shows the forest's sites with their domain controllers and subnets, the subnets, and the site
links ([ADR-0132](../architecture/adr/0132-active-directory-sites.md)).

Every change here applies to the whole forest, asks you to confirm your sign-in and to type the name of what is
changed, and is recorded in the audit log.

* **Create site**: letters, digits and hyphens. Pick the site link it replicates over.
* **Rename** and **Delete**: only an empty site can be deleted (no domain controllers, no subnets), and never
  `Default-First-Site-Name`.
* **Create subnet**: the network address and prefix length, such as `198.51.100.0/24` or `2001:db8::/48`.
  **Move** puts it in another site.
* **Change** on a site link: its cost, how often it replicates (15 to 10080 minutes, in steps of 15) and which sites
  it joins (at least two).

These changes normally need an Enterprise Administrator. If the directory refuses, set the organization's Active
Directory account, or give one with the request.
