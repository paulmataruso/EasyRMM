# ADR-0140: AD RMS status, read only

* Status: Accepted (2026-12-26); built.
* Builds on: [ADR-0073](0073-windows-management-modules.md) (module framework,
  pinned scripts, roles) and [ADR-0076](0076-server-role-modules.md) (one view
  per server role in the Roles tab).

## Context

Active Directory Rights Management Services is a legacy role: Microsoft points
customers to Microsoft Purview Information Protection. Some customers still run
it. An MSP needs to know whether such a server is healthy and when its
certificate ends, and nothing more.

## Decision

* One module, `adrms`, with one action, `adrms.status`, and one permission,
  `adrms.view` (Site Administrator and above). **There is no write action**, and adding
  one needs a new ADR.
* The agent reports the role `ad_rms` when the Active Directory Rights
  Management Server role service is installed (`Win32_ServerFeature` ID 253),
  as `unconfigured` until the registry holds `DRMS\ConnectionString`. The role
  has no service of its own to look for.
* A server with no cluster answers only that it is not configured.
* The addresses, servers and service connection point come from the AD RMS
  administration PowerShell provider, which works as SYSTEM. When it cannot be
  read (database stopped, web site down) the rest is still shown, with a note.
* The provider does not give the licensor certificate's end date, so it is read
  from the configuration database: the latest `UNTIL` in the certificate's own
  XrML. Only the server name is taken from the connection string; the string
  itself never leaves the computer.
* The application pool, the services the cluster needs (the web server,
  Message Queuing and the Windows Internal Database where present) and the last
  20 warnings and errors the role wrote to the Application log are read from
  Windows.
* The read is a stored snapshot (5 minutes), with no schedule and no alerts.

## Consequences

* A root cluster's licensor certificate is normally issued for some 250 years,
  so the 60-day warning in the console rarely has anything to say. It is there
  for a certificate that was issued for less.
* The TLS certificate of an `https` cluster address is not read here.
* With a SQL Server database on another computer, SYSTEM (the computer's
  account) may not be allowed to read it; the certificate's end then shows as
  not readable.
