# Roles and permissions

Source of truth: `server/internal/rbac/rbac.go`. Tests in `rbac_test.go`
enforce that higher roles are strict supersets of lower ones.

## Scopes

* **Platform** — Super Administrator only.
* **Organization** — every site in one organization.
* **Site** — one site. Site-scoped roles can read the parent organization's
  record but never manage the organization, its users or its patching
  rules (`patch.configure`).

## Permissions

| Permission | Read-Only | Technician | Site Admin | Org Admin | Super Admin |
|---|:-:|:-:|:-:|:-:|:-:|
| `org.view`, `site.view`, `device.view`, `script.view`, `job.view`, `software.view`, `patch.view`, `monitoring.view`, `alert.view`, `report.view`, `doc.view`, `automation.view` | ✓ | ✓ | ✓ | ✓ | ✓ |
| `device.edit`, `device.remote_desktop`, `device.rdp_credentials.save`, `device.rdp_credentials.use` (a shared saved RDP credential, [ADR-0079](../architecture/adr/0079-saved-rdp-credentials.md)), `device.terminal`, `device.files`, `doc.manage`, `doc.credential_reveal`, `log.view`, `eventlog.view` | | ✓ | ✓ | ✓ | ✓ |
| `script.run`, `job.manage`, `job.view_sensitive`, `software.manage`, `patch.manage`, `alert.manage` | | ✓ | ✓ | ✓ | ✓ |
| `doc.view_restricted`, `site.manage`, `device.retire`, `device.harden`, `device.configure`, `eventlog.manage`, `disk.selftest`, `script.manage`, `monitoring.manage`, `device.rdp_credentials.manage_shared`, `enrollment.manage`, `user.view`, `audit.view`, `report.manage` (scheduled reports) | | | ✓ | ✓ | ✓ |
| `org.manage`, `user.manage`, `patch.configure`, `patch.force_restart`, `log.view_sensitive`, `eventlog.clear_security`, `automation.manage` | | | | ✓ | ✓ |
| `org.create`, `settings.manage` | | | | | ✓ |
| `defender.view`, `ad.view`, `ad.helpdesk`, `dhcp.view`, `print.view`, `backup.view`, `defender.manage`, `print.manage`, `backup.manage` | | ✓ | ✓ | ✓ | ✓ |
| `ca.view`, `dns.view`, `shares.view`, `ad.view_sensitive`, `adfs.view`, `nps.view`, `adlds.view`, `adrms.view`, `dns.manage`, `dhcp.manage`, `shares.manage` | | | ✓ | ✓ | ✓ |
| `hyperv.view`, `hyperv.operate` (start, save, pause, resume, shut down, restart, turn off and reset with a step-up, create and rename a checkpoint) | | ✓ | ✓ | ✓ | ✓ |
| `hyperv.manage`, `hyperv.destroy`, `hyperv.console` (open a VM's console, or download its `.rdp` file, through the host) | | | ✓ | ✓ | ✓ |
| `capture.run`, `capture.view` (packet capture, [ADR-0110](../architecture/adr/0110-packet-capture.md): start, stop, delete, open and download a capture; each also needs a step-up) | | | ✓ | ✓ | ✓ |
| `ca.manage`, `ad.manage`, `ad.reset_password` | | | | ✓ | ✓ |
| `quickassist.view`, `quickassist.link.create`, `quickassist.session` (Quick Assist, [ADR-0080](../architecture/adr/0080-quick-assist.md)) | | ✓ | ✓ | ✓ | ✓ |
| `quickassist.link.permanent`, `quickassist.session.takeover`, `quickassist.install`, `quickassist.engine.select` | | | | ✓ | ✓ |
| `notification.manage` (an organization's notification channels: change, test, reveal; the platform's own are a super administrator's; [ADR-0053](../architecture/adr/0053-one-notification-sender.md)) | | | | ✓ | ✓ |

`job.view_sensitive` opens what a run printed and a job's argument values,
which can hold secrets; `job.view` shows the jobs and runs without them.
Read-Only does not hold it: it is the natural role for a customer's own
staff, and a script's output is where a technician's recovery password or
token ends up. Every read is recorded in the audit log
([Scripts and jobs](../operations/scripts-and-jobs.md#who-sees-output-and-arguments),
[ADR-0063](../architecture/adr/0063-who-sees-job-output-and-arguments.md)).

`doc.view_restricted` reads, marks and unmarks the pages that are
restricted ([Documentation pages](../operations/documentation-pages.md#restricted-pages));
`doc.credential_reveal` reads a stored credential's user name and, with a
second factor and a reason, its secret
([Credentials](../operations/credentials.md)). Neither is a view permission.

`doc.view` and `doc.manage` read and change the customer record: an
organization's contact information and hours, sites' addresses and hours,
contacts and places, and the files kept with them ([Files kept with a
customer](../operations/customer-files.md)). They apply where the role is, and a site-scoped role
sees its sites' contacts and places, not the organization's own contacts
([The customer record](../operations/customer-record.md#who-can-see-and-change-what),
[ADR-0066](../architecture/adr/0066-customer-documentation-and-assets.md)).

`eventlog.view` opens the Event logs tab of a Windows device: its channels, and a query over them with each event's fields, message and XML, for every
channel but Security and without sensitive fields; reading a result needs `job.view_sensitive` as well, and only the person who asked reads it
([ADR-0068](../architecture/adr/0068-remote-event-viewer.md)). `log.view_sensitive` (ADR-0060's) opens the Security log and the sensitive fields
(command lines, scripts, service and task definitions) in that tab: it is held from Organization Administrator up and **only from an
organization-wide grant**, never from a site's. A query that asked for sensitive data is read again only by someone who still holds it.

`eventlog.manage` (Site Administrator and up, at their sites) changes a channel's size, retention and on/off setting and clears it, for every channel but
Security; `eventlog.clear_security` (Organization Administrator and up, **only from an organization-wide grant**) does the same for the Security log.
Each change needs a step-up, the computer's name typed for a clear, and is recorded ([ADR-0068](../architecture/adr/0068-remote-event-viewer.md)).
Reading the result of a change needs `job.view_sensitive` as well.

Exports and files of the event viewer ([ADR-0068](../architecture/adr/0068-remote-event-viewer.md)): CSV and JSON lines of events a person may see need
`eventlog.view`; a file of JSON lines is downloaded only by the person who asked. An `.evtx` of a filter needs `log.view_sensitive` and a step-up, and
is the asker's alone. A cleared log's backup is downloaded by holders of `eventlog.manage` (`eventlog.clear_security` for the Security log) at the
device who also hold `log.view_sensitive` (organization-wide), with a step-up. The space all files may take is `settings.manage`. Saved searches are the
person's own.

`log.view` reads a device's agent logs: the records of the EasyRMM agent,
the EasyPatch agent and MeshAgent. It is held from Technician up, not by
Read-Only, as logs can hold user names, paths and host names. Turning
verbose logging on or off for a device or a group needs `device.edit`
([Agent logs](../operations/agent-logs.md),
[ADR-0069](../architecture/adr/0069-recovery-agent-logs-and-one-device-tree.md)).

The Windows management modules ([ADR-0073](../architecture/adr/0073-windows-management-modules.md))
each have a `.view` and a `.manage` permission (Active Directory also has
`ad.reset_password`, `ad.view_sensitive` and `ad.helpdesk`, which lets a Technician unlock, enable, disable and reset the password of an
ordinary user, never a protected or service account). Read-Only holds none of them:
module state (users, shares, printers, certificates, backup paths) is more
than a status light. Active Directory, certificate authority, DNS and DHCP
power reaches the whole domain, not one site, so `ad.manage` and
`ca.manage` start at Organization Administrator.

Hyper-V ([ADR-0099](../architecture/adr/0099-hyper-v-management.md)) has four
permissions, and a fifth for the console (below). `hyperv.view` reads. `hyperv.operate` changes a virtual machine's
run state and its checkpoints; a Technician may turn off or reset a hung VM,
with a step-up. `hyperv.manage` creates and changes VMs, devices, switches,
disks and host settings, exports and imports. `hyperv.destroy` deletes a VM, a
checkpoint, a switch or a disk, applies a checkpoint and shrinks or merges a
disk; every one of these needs a step-up. The console's picture and keys use
`device.remote_desktop`. Read-Only holds none of them.

Get help ([ADR-0121](../architecture/adr/0121-get-help.md)) adds no permission. Seeing requests needs
`alert.view`; taking, noting and closing them `alert.manage`; screenshots and Connect `device.remote_desktop`,
each on the computer the request came from. Turning it on needs `org.manage`, or `site.manage` for a site.

The TacticalRMM import ([ADR-0123](../architecture/adr/0123-importing-from-tacticalrmm.md)) adds no permission: it is a
super administrator's only, since it makes organizations and runs EasyRMM's installer on customers' computers across
tenants, and **Connect** and **Move computers** need a step-up.

`hyperv.console` ([ADR-0104](../architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md))
opens a VM's console, or downloads its `.rdp` file, through the host. It is a
Site Administrator's and up, and **a Technician does not hold it**: the account
that signs in to a console is a Hyper-V Administrator of the host, which reaches
every VM on that host. It does not replace `device.remote_desktop`, which is
also needed at the host's site and, when the VM is linked to a device, on that
device. Every open needs a step-up and is recorded.

## Granting roles

A user may grant or revoke an assignment only if:

* they are a Super Administrator, or
* they hold `user.manage` over the assignment's scope **and** the role's rank
  is at or below their own best role in that scope.

Only Super Administrators grant Super Administrator.

## What one organization learns about others

Organizations are separated by row-level security under every query, and
by a permission check against each row's organization and site above it.
Two platform-wide facts still cross the boundary, and are kept to a
minimum:

* **Organization names are unique on the server**, so that they are never
  ambiguous in a Super Administrator's lists. Renaming an organization
  therefore needs `org.manage` platform-wide (a Super Administrator).
  Otherwise an Organization Administrator could try names until one was
  "already taken" and learn another customer's name. Organization
  Administrators still edit their organization's time zone, sites and users.
* **Accounts are platform-wide**, so that one person can hold roles in
  several organizations. Inviting an email address that already has an
  account answers "An account with this email address already exists",
  which tells an Organization Administrator that the address is in use on
  this server, though not where. No answer could hide this, because the
  outcome differs either way: an account is created, or it is not. Closing
  it would take invitations that an existing account accepts first. If
  customers' administrators must not learn whether an address has an
  account, keep `user.manage` with your own staff: give customers Site
  Administrator or lower, and invite their users yourself.

Exports name the organizations whose data they contain. The `report.export`
audit entry is written once for each organization the export's rows come
from, under that organization (and its site, when all the rows share one).
Its administrators see the entry, and an export can be recorded only where
its data came from. An export with no rows is recorded at platform level.
