# ADR-0125: An organization's Active Directory account

* Status: Accepted (2026-12-26); built.
* Amends [ADR-0075](0075-active-directory.md) section 3, which said "A stored, delegated service account is **not**
  built". Builds on [ADR-0066](0066-customer-documentation-and-assets.md#credentials) (stored credentials) and
  [ADR-0073](0073-windows-management-modules.md) (module actions and their secrets).
* Asked for by the owner (2026-12-26): "On the Org Credentails page, can you please add a spot for Active Directory
  creds, so anything that needs AD accesss can use them." Those words are the only owner decision here. The rest is
  the writer's call and the owner can overturn it.

## Context

Changes to a directory run as SYSTEM on a domain controller, so the directory's own audit log names the computer.
A named administrator's password could be sent with one request, but the console never offered it. Two other places
ask for a domain user and password each time: a Windows Backup to a network share, and installing the agent in a
domain-joined Hyper-V machine.

## Decision

1. **Storage.** A stored credential of a new kind, `ad_account` (migration 00237), sealed in the keystore like every
   other. At most one per organization and one per site. A site's account is used in place of the organization's for
   the computers of that site. The domain is part of the user name (`DOMAIN\user` or `user@domain.example`), so there
   is no new column.
2. **Its own card and routes.** The card is at the top of the Credentials tab. Setting, replacing and removing it
   need `doc.manage` at that level and a second factor. The generic credential routes refuse the kind, so that no
   change skips the check of the name or the second factor. Showing or copying the password is the credential's own
   reveal, with its rules.
3. **Use.** The server reads it from the keystore while it makes the job, and each read is an audit record
   (`credential.reveal` by the system) naming the credential, the computer, the person who asked, the action and the
   job. The password is never sent to a browser and is not in the job's signed parameters; it is sealed for delivery
   like a typed password, and such a job waits at most ten minutes for its computer.
   * Every change in the Active Directory module is made as the account when one applies. Reads stay SYSTEM's. With
     no account, changes are SYSTEM's as before. A request that carries its own user name is that user's.
   * A Windows Backup share target and a Hyper-V agent install into a Windows machine offer the account as a choice.
     It is never picked on its own. Both ask for a second factor.
4. **No fallback.** With an account set and the keystore unable to open it, the change is refused
   (`keystore_sealed`); it is never made as SYSTEM instead.
5. **Test.** A read-only action signs in to a domain controller of the account's domain and says whether the name
   and password were accepted. It needs `doc.manage` and `ad.manage`. It does not say what the account may do.
6. **Export and import.** The account is exported with the other credentials. A restore leaves the account already
   set at a level and counts the file's as already there.

## Consequences

* The directory's audit log names the account, not the technician; EasyRMM's audit log still says who asked.
* A person who may unlock a user (help desk) now does it with the account's rights. The guards of ADR-0075 section 4
  on protected and service accounts apply as before. SYSTEM on a domain controller already had full control, so this
  adds no reach there.
* A computer that is given the password can keep it: Windows Backup stores it in its policy, and a Hyper-V host signs
  in to a guest with it. Whoever controls that computer, or the share or machine it signs in to, may capture it. The
  choice asks for a second factor and says so. Use an account with only the rights the work needs.
* A forest with several domains has one account per organization or site; a domain that needs another account needs
  its own site, or changes there fail with the directory's refusal.
* Group Policy, DNS, DHCP, certificate authority and LAPS actions take no credential and still run as SYSTEM.
