# Active Directory Federation Services (AD FS)

A server with the AD FS role shows an **AD FS** section on its **Roles** tab, to anyone with `adfs.view` (Site Administrators
and above). It only reads; nothing on the server is changed. A Web Application Proxy does not get the section.

It shows:

* The service and the account it runs as, the federation service name, whether this server is the primary or a
  secondary, the kind of configuration database, the farm level, the farm servers and the automatic rollover settings.
* The certificates, the one that expires first at the top: amber under 30 days, red once expired. For token
  certificates with automatic rollover on, when the new one is made and when it takes over. After a rollover, partners
  that do not read your metadata need the new certificate from you.
* Relying party trusts with their health: an expired partner certificate, a failed metadata check, or settings that
  differ from the partner's published metadata. A trust without monitoring is marked **Not monitored**: AD FS will not
  notice when that partner changes its metadata.
* The last 30 warnings and errors of the **AD FS/Admin** event log.

The HTTPS certificate is not renewed automatically by AD FS. Install the new one on every farm server and set it with
`Set-AdfsSslCertificate`.

On a secondary server of a farm that uses the Windows Internal Database, open the primary server to see the token
certificates and trusts.
