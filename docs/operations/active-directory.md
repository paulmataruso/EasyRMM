# Active Directory

A domain controller's page has a **Directory** view: the domain, its health, its users, groups and computers, and the
changes your role allows. Design: [ADR-0075](../architecture/adr/0075-active-directory.md). One controller per domain
receives every change; the view on another says so and only reads.

## Who the changes are made as

With no Active Directory account stored, a change runs on the controller as the controller itself, and the
directory's own audit log names that computer. EasyRMM's audit log records who asked.

With an [Active Directory account](credentials.md#the-active-directory-account) stored for the site or the
organization, every change is made as that account, and the directory's log names it. The view says which account
that is. The account needs the rights to make the change; a refusal by the directory is shown as it is.

If the keystore is sealed while an account is set, changes are refused until you open it under
**Settings, Keystore**. They are never made as the controller instead. Reading the directory is not affected.
