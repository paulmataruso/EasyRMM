# Active Directory

The **Directory** tab of a domain controller manages its domain ([ADR-0075](../architecture/adr/0075-active-directory.md)).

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
