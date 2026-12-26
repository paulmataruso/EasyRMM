# Active Directory

The Directory view of a domain controller's device page (ADR-0075).

## Reports

Choose a report in the Reports section; it is read from the controller by itself (ADR-0131). Nothing is changed
until you use a button on a row, which needs the same permission and confirmation as on the other cards. A report
shows 100 rows at a time; Export CSV holds the rows shown, so choose Show more first when you want all of them.

* **Last sign-in** comes from `lastLogonTimestamp`, which the directory updates only about every 14 days.
* **Recent lockouts** are read from the Security log of the controller you have open (event 4740). Open the view on
  the PDC emulator to see them all; the report warns you when you are elsewhere. An empty list can also mean the log
  has been overwritten, or that auditing of user account management is off on the domain controllers.
* **Empty groups** leaves out the built-in groups.
