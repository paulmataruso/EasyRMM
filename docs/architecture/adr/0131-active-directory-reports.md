# ADR-0131: Read-only account reports on a domain controller

Status: Accepted (2026-12-26)

## Context

The Directory view (ADR-0075) lists users, groups and computers, but the questions an administrator asks when
tidying a domain ("who has not signed in for months?", "who was locked out today, and from where?") need filters the
lists do not have.

## Decision

Two read actions, both needing `ad.view`, with no change in them:

* `active_directory.account_report` takes a report name and, for the stale and expiring reports, a number of days.
  The reports are: users and computers that stopped signing in (enabled accounts, `lastLogonTimestamp`), users never
  signed in, password never expires, password not required, disabled users and computers, accounts expiring soon,
  empty groups, and users locked out now. One action, not nine, because they differ only in the LDAP filter and share
  the paging, the row shape and the protection check.
* `active_directory.lockout_events` reads event 4740 from the Security log of the controller the job runs on. It is a
  separate action because it reads another source and returns events, not accounts.

A report is paged as `user_list` is (sorted by account name, the cursor a range on that indexed name, 100 rows a
page, the result held under the framework's size limit), so a large domain is never read whole and the console says
when there is more. The lockout list is the newest 100 events at most and says when there were more.

Each row carries the protection the guard computes, and the console offers on it the changes that already exist
(unlock, reset password, enable, disable; disable a computer; add a member to or delete an empty group) with the
same dialogs and rules as the other cards. The changes are on the row itself and not a jump to another card: the
cards are paged, so the account might not be loaded there.

CSV is made in the browser from the rows shown, with the same formula guard as the server's CSV files.

## Consequences

* `lastLogonTimestamp` is replicated and updated only about every 14 days, so a last sign-in can be up to 14 days
  behind. The console says so. The exact time (`lastLogon`) would need every controller to be asked.
* Lockouts are recorded on the PDC emulator (and on the controller that refused the sign-in). The result names the
  controller read and the PDC emulator, and the console warns when they differ. An empty list can also mean the log
  has been overwritten (the console shows how far it goes back) or that account management auditing is off.
* Built-in groups are left out of the empty groups report, as are groups that some account has as its primary group.
* `ad.view` sees the reports: they hold account names, states and dates, not the personal fields of `user_get`.
