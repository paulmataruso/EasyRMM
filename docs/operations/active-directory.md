# Active Directory

A domain controller's page has a **Directory** view: the domain, its health, its users, groups, computers and the rest
of the directory, and the changes your role allows. Choose a section in the list on the left. Design:
[ADR-0075](../architecture/adr/0075-active-directory.md). Reading needs `ad.view`; changing needs `ad.manage`. One
controller per domain receives every change; the view on another says so and only reads.

## Who the changes are made as

With no Active Directory account stored, a change runs on the controller as the controller itself, and the
directory's own audit log names that computer. EasyRMM's audit log records who asked.

With an [Active Directory account](credentials.md#the-active-directory-account) stored for the site or the
organization, every change is made as that account, and the directory's log names it. The view says which account
that is. The account needs the rights to make the change; a refusal by the directory is shown as it is.

If the keystore is sealed while an account is set, changes are refused until you open it under
**Settings, Keystore**. They are never made as the controller instead. Reading the directory is not affected.

## Computer accounts

The **Computers** section of a domain controller's Directory view lists the domain's computer accounts
([ADR-0129](../architecture/adr/0129-computer-accounts-and-the-domain-trust.md)). **Details** shows
one of them: operating system, organizational unit, last sign-in (to about two weeks), when its password changed,
whether LAPS holds a password for it, and how many BitLocker recovery keys are stored with it. A name that matches a
device of the organization links to it.

With `ad.manage` you can enable, disable, move, reset or delete the account. **Reset account** breaks the computer's
trust with the domain until it is repaired or joins again. **Delete** asks separately before it deletes BitLocker
recovery keys with the account. Domain controllers and protected computers are only shown.

## Repairing a computer's trust with the domain

On the page of a Windows computer, **Domain trust** tests the computer's trust with its domain. To repair it, type the
computer's name. The repair signs in with the Active Directory account of the organization or the site, so one has to
be set on the Credentials page. It is not offered on a domain controller, and the computer has to be online with the
EasyRMM agent. A computer whose trust is broken can still be reached, because the agent does not use the domain.

## Organizational units

Choose a unit in the tree to see its description, what is inside it and which
group policies are linked to it. With permission to manage the directory you can
create, rename, move, edit and delete units
([ADR-0128](../architecture/adr/0128-organizational-units.md)).

* **Delete** works only on an empty unit. Move or delete what is inside first.
* **Protect from accidental deletion** is on for new units. To delete or move a
  protected unit, tick the box in the dialog that turns protection off. After a
  move it is turned on again.
* Built-in containers and **Domain Controllers** are never changed. A unit that
  holds a domain controller or a privileged account is not moved.
* Renaming or moving a unit changes its path. Update scripts, synchronization
  tools and application settings that name it.
* Group policy links are changed in Group Policy, not here.

## Password and lockout policies

The Directory view of a domain controller has a **Password policies** section ([ADR-0130](../architecture/adr/0130-password-and-lockout-policies.md)).

* **Domain policy** is what every account has unless a policy below counts for it. If a Group Policy linked at the
  domain also sets it (usually the Default Domain Policy), the section names it: that policy puts its own values
  back, usually within a few hours, so make lasting changes there.
* **Policies for certain users and groups** (fine-grained policies) apply to users and global security groups. When
  two fit a person, the one with the lower precedence number counts. A policy that applies to a protected account or
  group is shown but not changed here.
* A user's **Edit** window says which policy counts for them.

The domain needs a functional level of Windows Server 2008 or later for fine-grained policies.

## Reports

Choose a report in the Reports section; it is read from the controller by itself ([ADR-0131](../architecture/adr/0131-active-directory-reports.md)). Nothing is changed
until you use a button on a row, which needs the same permission and confirmation as in the other sections. A report
shows 100 rows at a time; Export CSV holds the rows shown, so choose Show more first when you want all of them.

* **Last sign-in** comes from `lastLogonTimestamp`, which the directory updates only about every 14 days.
* **Recent lockouts** are read from the Security log of the controller you have open (event 4740). Open the view on
  the PDC emulator to see them all; the report warns you when you are elsewhere. An empty list can also mean the log
  has been overwritten, or that auditing of user account management is off on the domain controllers.
* **Empty groups** leaves out the built-in groups.

## Recycle Bin

The **Recycle Bin** section ([ADR-0127](../architecture/adr/0127-ad-recycle-bin.md)) shows whether the directory's Recycle Bin is on.

**Turning it on** applies to the whole forest and can never be undone. It needs the permission to manage the directory, the
second factor and the forest's name typed. Windows asks for an Enterprise Administrator, so set the organization's Active
Directory account to one, or the change is refused as not allowed. The forest functional level must be Windows Server 2008 R2
or later. Only objects deleted after it is on can be restored.

**Restoring.** Deleted users, groups, computers, organizational units and other objects are listed newest first, with where
they were and when they were deleted. A deleted object is kept for the directory's deleted-object lifetime (usually 180 days).
Restore puts it back where it was, or in another organizational unit you pick, with its group memberships.

- If the unit it was in is deleted too, restore that unit first, or choose another. Restoring a unit does not restore what was
  inside it.
- A restore is refused while a live account has the same sign-in name, or an object there has the same name.
- Accounts that were in a privileged group, domain controllers and managed service accounts are not restored from the console.
  A service account needs the extra confirmation.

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

## Domain controller roles

The **Domain controller roles** section shows who holds each of the five operations master roles, whether the holder
answers, and what stops working while it is down ([ADR-0134](../architecture/adr/0134-domain-controller-roles.md)).

**Move roles** transfers roles to another writable controller. Do this before retiring or rebuilding a holder. Both the
old and the new holder must be online. It needs `ad.manage`, your second factor and the new holder's name typed. The
directory also requires rights of the account that does it: Domain Admins for the PDC emulator, RID master and
Infrastructure master, Enterprise Admins for the Domain naming master, Schema Admins for the Schema master. The
controller's own computer account has none of these, so set the Active Directory account on the **Credentials** tab of
the organization or the site first; without it the move is refused.

### A holder that is gone for good

EasyRMM does not seize roles. Seize only when the holder will never return: **it must never be connected to the network
again** (wipe it, then remove its records from the directory). Read Microsoft's guidance on transferring and seizing
operations master roles first. Then, on a healthy domain controller, in an elevated PowerShell:

```powershell
Move-ADDirectoryServerOperationMasterRole -Identity <new-holder> -OperationMasterRole PDCEmulator,RIDMaster -Force
```

Name only the roles the lost computer held: `SchemaMaster`, `DomainNamingMaster`, `PDCEmulator`, `RIDMaster`,
`InfrastructureMaster`.

## Service accounts

The Directory view of a domain controller has a **Service accounts** section ([ADR-0135](../architecture/adr/0135-group-managed-service-accounts.md)) for group managed service
accounts: accounts whose password Windows makes and changes by itself.

* **KDS root key.** Domain controllers need it before the first account can be made. If the forest has none, **Create
  key** makes it once for the whole forest. It can be used 10 hours later, when every domain controller has it; the
  section shows the time. This needs the agent's own account on the controller; no other credential is used for it.
* **Create service account.** Give a name of up to 15 characters and choose the computers, or a group of computers,
  that may use it. A group is easier to change later. The password interval (30 days unless you say otherwise) cannot
  be changed afterwards.
* **On the computer that uses it**, set the service or task to sign in as `DOMAIN\name$` with no password. A computer
  added to the allowed group needs a restart before it can use the account. To test there, use
  `Test-ADServiceAccount` (part of the Active Directory PowerShell module); the console does not do this.
* **Delete** stops every service that signs in with the account.
* An account that is in a privileged group is shown but not changed here.

## SYSVOL replication

SYSVOL holds the Group Policy files and sign-in scripts. If Group Policy
applies on some computers and not others, look here first: open a domain
controller, **Roles**, **Active Directory**, *SYSVOL replication*.

| What you see | What to do |
|---|---|
| The old File Replication Service is still in use | Finish the move to DFS Replication with `dfsrmig` before adding a newer controller |
| SYSVOL or NETLOGON not shared | Read that controller's last event; open the view on it |
| Paused on this controller (event 2213) | Back up SYSVOL, then **Resume replication** |
| Event 4012 | The controller was away too long; it needs a non-authoritative synchronization |
| Events 5002, 5008, 5014 | The controllers cannot talk to each other; check the network and the other controller |

A controller usually may not read another one's replication state, events or
backlog: open the view on each controller. Shares are seen from either side.
Forcing a rebuild of SYSVOL is not done from the console; follow
[Microsoft's article](https://learn.microsoft.com/en-us/troubleshoot/windows-server/group-policy/force-authoritative-non-authoritative-synchronization).
The design is [ADR-0136](../architecture/adr/0136-sysvol-replication-health.md).
