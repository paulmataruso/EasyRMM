# Documentation

Everything about running, using and building EasyRMM. Start with the
[README](../README.md) for what it is, and the
[Docker deployment](deployment/docker.md) to install it.

## Deploy

* [Docker deployment](deployment/docker.md): requirements, install, TLS
  modes, running without DNS, remote access, Authentik, the patching engine,
  retention and the containers' security.
* [Running behind NGINX](deployment/nginx.md): TLS offload to an existing
  reverse proxy.
* [Installing the EasyRMM agent](deployment/agents.md): tokens, approval,
  Windows and Linux install commands, updates and uninstalling.
* [The EasyPatch agent](deployment/patching-agent.md): how EasyRMM installs
  it, what it puts on Windows and Linux, its logs, updates and
  troubleshooting.
* [Active Directory](operations/active-directory.md): a domain controller's
  Directory view, from users and computers to reports, sites, trusts, domain
  controller roles, service accounts and SYSVOL replication.
* The other server roles: [AD FS](operations/ad-fs.md), [Network Policy
  Server](operations/nps.md), [AD LDS](operations/ad-lds.md) and
  [AD RMS](operations/ad-rms.md).
* [Upgrading EasyRMM](operations/upgrading.md) and
  [Backup and restore](operations/backup-restore.md).
* [Importing a standalone EasyPatch](operations/import-easypatch.md): moving
  an EasyPatch 1.4 to 1.10 server, its agents and history into EasyRMM.
* [Importing from TacticalRMM](operations/import-tacticalrmm.md): clients,
  sites and computers, then EasyRMM's agent installed through TacticalRMM.

## Use

* [The customer record](operations/customer-record.md): contact
  information, addresses, business hours, contacts and places.
* [Documentation pages](operations/documentation-pages.md): pages, versions, search, restricted pages and the export for each customer.
* [Credentials](operations/credentials.md): logins and keys sealed in the keystore, shown with a second factor.
* [Files kept with a customer](operations/customer-files.md): contracts,
  diagrams and photos with an organization, site or asset; storage limits.
* [Network documentation](operations/network-documentation.md): VLANs,
  subnets, assigned addresses and internet connections.
* [Custom fields and CSV import](operations/custom-fields-and-import.md):
  your own fields on records, and importing contacts and assets.
* [Patching](operations/patching.md): status, scans, installs, restarts,
  holds, policies, reports, alerts and the engine's settings.
* [Inventory and health](operations/inventory.md)
* [Disk health](operations/disk-health.md): what each state and reason
  means, and what is read where.
* [Hardware health beyond disks](operations/hardware-health.md): memory
  modules, batteries, hardware errors, temperatures, fans and RAID.
* [Alerts](operations/alerts.md)
* [Scripts and jobs](operations/scripts-and-jobs.md)
* [Installing, updating and removing software](operations/software.md)
* [Moving devices](operations/moving-devices.md): between device groups, sites
  and organizations, and what follows.
* [Hardening Linux computers](operations/hardening.md): checks, each
  device's findings, and drift across the fleet.
* [Firewall rules](operations/firewall.md): the rule library, drop-downs for every field, editing a rule in place on Windows
  and Linux, and keep or revert.
* [Reports](operations/reports.md)
* [Antivirus and EasyRMM](operations/antivirus.md): the Microsoft Defender
  exclusions the Windows agent adds, what the device page shows, and the hash
  list for allow-listing.
* [The server log](operations/server-log.md): what the EasyRMM server itself
  logged, in the console.
* [Forwarding the audit log](operations/audit-forwarding.md) and, with it, device logs to syslog destinations ([log collection](operations/log-collection.md))
* [Mail](operations/mail.md): the mail server in the console or `.env`,
  the test message, and the limits.

## Secure

* [Notification channels](operations/notifications.md): email and signed webhook
  channels, who manages them, the address policy, retries and limits.
* [Signing in](security/sign-in.md): passwords, second factors, security
  keys and passkeys, sessions.
* [Single sign-on](security/single-sign-on.md) with OpenID Connect.
* [Roles and permissions](security/rbac.md)
* [Threat model](security/threat-model.md)
* [Security review before the first release](security/security-review.md)
* Outside `docs/`: [SECURITY.md](../SECURITY.md) (reporting
  vulnerabilities), [PRIVACY.md](../PRIVACY.md) and
  [CODE_SIGNING.md](../CODE_SIGNING.md).

## Understand

* [Architecture](architecture/overview.md): the system, its components and
  how they fit.
* [Network](architecture/network.md): ports, names and the firewall.
* [Database](architecture/database.md): schema, roles and row-level
  security.
* [Patching engine](architecture/patching-engine.md): how patching works
  inside.
* [Architecture decision records](architecture/adr/README.md): why it is
  built this way.
* [Feature plan](architecture/feature-plan.md): how the next nine
  features will work and the order they are built in.
* [MSP feature plan](architecture/feature-plan-msp.md): the twelve
  features asked for on 2026-11-21 and a keystore for recovery keys,
  planned from the owner's
  [requirements](architecture/requirements/2026-11-21-msp-features.md).

## Develop

* [Development guide](development/README.md): layout, builds, tests and CI.
* [Developing the technician console](development/web-console.md)
* [Drills](development/drills.md): backup and restore, load and soak.
* [Hand test: software on Windows](development/windows-software-hand-test.md):
  winget and Chocolatey on a real computer.
* [Releasing](development/releasing.md)
* [Diagrams](images/diagrams/README.md): how the diagrams are drawn.
* Outside `docs/`: [CONTRIBUTING.md](../CONTRIBUTING.md),
  [DESIGN.md](../DESIGN.md) and [PRODUCT.md](../PRODUCT.md).
