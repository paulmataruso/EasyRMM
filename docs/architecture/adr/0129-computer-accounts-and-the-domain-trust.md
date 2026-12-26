# ADR-0129: Computer accounts, and repairing a computer's trust with the domain

* Status: Accepted (2026-12-26); built.
* Builds on [ADR-0075](0075-active-directory.md), which could list computer accounts and disable one, and
  [ADR-0125](0125-the-active-directory-account.md) (the organization's Active Directory account).
* Asked for by the owner (2026-12-26) as part of the rest of Active Directory. The choices below are the writer's
  and the owner can overturn them.

## Decision

1. **One computer account** can be read (operating system, organizational unit, state, last sign-in, password age,
   created, description, managed by, BitLocker recovery key count, whether LAPS has stored a password), enabled,
   disabled, moved, reset and deleted. Changes need `ad.manage`; enable, disable, reset and delete need the typed
   confirmation and a second factor.
2. **LAPS.** Only the password's expiry time is looked for, which is set when a password has been stored. No
   password attribute is read.
3. **Refused.** A domain controller (by primary group, account flags, the Domain Controllers container, or being
   the computer the script runs on) and a computer in the protected set of ADR-0075 section 4 (a member of a
   privileged group, `adminCount`) are only shown.
4. **Reset account** sets a random password that nobody learns. The directory tools' "Reset Account" sets the
   computer's name, which is guessable; either way the computer has to repair its trust or join again.
5. **Delete** removes objects under the account with it. When they include BitLocker recovery keys the delete is
   refused unless deleting them is chosen. An account protected from accidental deletion is refused.
6. **Repair the trust** runs on the member computer itself, from the device page's "Domain trust" action, not on a
   domain controller. It tests with `Test-ComputerSecureChannel`, and on request runs it again with `-Repair` and the
   Active Directory account, which only the server supplies. It needs `ad.manage`, the computer's name typed and a
   second factor. It refuses a domain controller and a computer that is not joined. It is a module of its own
   (`domain_member`) with no role and no toggle.
7. **Link to the device.** A computer account whose name is the hostname or name of a device of the same
   organization links to it. It is a match by name in the browser, not a stored relation.

## Consequences

* The console does not know a computer is a domain member before asking it, so "Domain trust" is offered on every
  Windows computer with an agent and says when the computer is not a member.
* A rebuilt computer with the same name as a device links to that device record.
