# ADR-0137: AD FS health, read only

* Status: Accepted (2026-12-26); built.
* Builds on: [ADR-0073](0073-windows-management-modules.md) (the module framework),
  [ADR-0076](0076-server-role-modules.md) (server role modules).

## Context

A federation server usually fails an organization quietly and then all at once: a certificate runs out (token signing,
token decrypting or the HTTPS certificate), or a partner changes its metadata and its relying party trust stops
working. All of this is visible on the server, but only to someone who goes and looks.

## Decision

* A new role module `adfs` (role `ad_fs`), offered on a server that has both the AD FS service and the ADFS PowerShell
  module. A Web Application Proxy has the service but not the module and is not offered it. A server with the role
  that was never set up is reported as unconfigured.
* A new permission `adfs.view`, held by Site Administrators and above. There is no manage permission, because nothing changes.
* Three read actions, run as SYSTEM: `adfs.status` (service, account, farm role, database kind, farm members,
  certificates and the rollover dates), `adfs.trusts` (relying party and claims provider trusts) and `adfs.events`
  (the last 30 warnings and errors of the `AD FS/Admin` log).
* Of the configuration database only its kind (Windows Internal Database or SQL Server) and the SQL Server's name
  leave the computer, never the connection string. Passwords quoted in event messages are removed on the computer.
* A certificate with fewer than 30 days left is shown in amber, an expired one in red. Secondary token certificates
  are listed but not counted: they are what a rollover leaves behind.
* On a secondary server of a Windows Internal Database farm the farm settings, token certificates and trusts are not
  read; the console names the primary server.

## Not decided here: changes

Renewing or rolling over certificates is a later candidate. The HTTPS certificate is the one most often missed, and
renewing it needs a new certificate that the MSP brings from its certificate authority, with its private key, on every
farm member; that is a file and secret upload with its own design. Rolling a token certificate early
(`Update-AdfsCertificate`) breaks every partner that has not yet read the new one, so it needs its own warnings.

No alert kinds are added yet.
