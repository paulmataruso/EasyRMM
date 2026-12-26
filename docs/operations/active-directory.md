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

## Computer accounts

The Computers card of a domain controller's Directory view lists the domain's computer accounts. **Details** shows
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
