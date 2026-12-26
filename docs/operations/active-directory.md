# Active Directory

## Service accounts

The Directory view of a domain controller has a **Service accounts** section (ADR-0135) for group managed service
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
