# ADR-0134: Domain controller roles (operations masters)

* Status: Accepted (2026-12-26); built.
* Builds on: [ADR-0075](0075-active-directory.md), whose rules for credentials, step-up, confirmation and audit hold
  here unchanged.

## Context

A forest has two operations master roles (Schema master, Domain naming master) and each domain three (PDC emulator,
RID master, Infrastructure master). The health check of ADR-0075 only said that each has a holder. Moving a role
before a controller is retired or rebuilt needed PowerShell on the controller.

## Decision

1. `active_directory.fsmo_read` (`ad.view`) reads the five holders, the same way the health check does, the holder's
   site, and whether the holder answers an anonymous LDAP read of its RootDSE (3 seconds to connect, 5 for the reply).
   It also lists the writable controllers of the forest; a read-only controller is never offered.
2. `active_directory.fsmo_move` (`ad.manage`, step-up, typed confirmation naming the new holder) **transfers** one or
   more roles with `Move-ADDirectoryServerOperationMasterRole`, one role at a time, never with `-Force`. It refuses an
   unknown or read-only target, the current holder, a domain role for a controller of another domain, and a target or
   a current holder that does not answer. A failure after the first role says what had already moved. The audit row
   holds the request and the holders before and after.
3. **Seizing is not offered.** Seizing (`-Force`) is for a holder that is gone for good. That computer must never come
   back online afterwards, or two controllers act as the holder; for the RID and Schema masters this can damage the
   directory. It is done by hand, after reading Microsoft's guidance. The command is in
   [the operations page](../../operations/active-directory.md), not behind a button.
4. The Infrastructure master on a Global Catalog, in a forest of several domains where not every controller of the
   domain is a Global Catalog, is warned about in the console and not refused.

## Consequences

The account that transfers needs the directory's rights for the role: Domain Admins for the three domain roles,
Enterprise Admins for the Domain naming master, Schema Admins for the Schema master. The controller's own computer
account does not have them: run as SYSTEM on a lab controller without an account, the transfer was refused; with a
domain administrator's account it moved the PDC emulator and RID master and back. So the Active Directory account of the
organization or site (ADR-0125), or one typed for the request, does the work, and the refusal says where to set it.
